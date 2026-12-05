import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../analysis.dart';
import '../video_engine.dart';

/// Speech on desktop with what the operating system provides: Windows'
/// System.Speech (voices and offline dictation), macOS `say`, Linux
/// `espeak-ng`. Nothing is downloaded.
abstract final class DesktopSpeech {
  static Future<ProcessResult> _powershell(String script, Map<String, String> env) => Process.run(
    'powershell',
    ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-Command', script],
    environment: env,
    stdoutEncoding: utf8,
  );

  static Future<List<SpeechVoice>> voices() async {
    try {
      if (Platform.isWindows) {
        final r = await _powershell(r'''
Add-Type -AssemblyName System.Speech
$s = New-Object System.Speech.Synthesis.SpeechSynthesizer
$s.GetInstalledVoices() | Where-Object { $_.Enabled } | ForEach-Object { $_.VoiceInfo.Name + '|' + $_.VoiceInfo.Culture.Name }
''', const {});
        return [
          for (final line in LineSplitter.split(r.stdout as String))
            if (line.contains('|')) _voice(line.split('|')[0].trim(), line.split('|')[1].trim()),
        ];
      }
      if (Platform.isMacOS) {
        final r = await Process.run('say', ['-v', '?'], stdoutEncoding: utf8);
        final voices = <SpeechVoice>[];
        for (final line in LineSplitter.split(r.stdout as String)) {
          final m = RegExp(r'^(.+?)\s+([a-z]{2}_[A-Z]{2})\s+#').firstMatch(line);
          if (m != null) voices.add(_voice(m.group(1)!.trim(), m.group(2)!.replaceAll('_', '-')));
        }
        return voices;
      }
      final r = await Process.run('espeak-ng', ['--voices'], stdoutEncoding: utf8);
      return [
        for (final line in LineSplitter.split(r.stdout as String).skip(1))
          if (line.trim().split(RegExp(r'\s+')) case [_, final lang, _, final name, ...]) _voice(name, lang),
      ];
    } on Object {
      return const [];
    }
  }

  static SpeechVoice _voice(String id, String locale) =>
      SpeechVoice(id: id, locale: locale, language: locale.split('-').first, offline: true);

  /// Speaks [text] into [outPath] (WAV, or AIFF on macOS; the path's
  /// extension is adjusted and returned).
  static Future<String> synthesize(String text, String outPath, {String? voice, double rate = 1}) async {
    final tmp = await File('$outPath.txt').writeAsString(text);
    try {
      if (Platform.isWindows) {
        final r = await _powershell(
          r'''
Add-Type -AssemblyName System.Speech
$s = New-Object System.Speech.Synthesis.SpeechSynthesizer
if ($env:JVE_VOICE) { try { $s.SelectVoice($env:JVE_VOICE) } catch {} }
$s.Rate = [int]$env:JVE_RATE
$s.SetOutputToWaveFile($env:JVE_OUT)
$s.Speak((Get-Content -Raw -Encoding UTF8 $env:JVE_TEXT))
$s.Dispose()
''',
          {
            'JVE_TEXT': tmp.path,
            'JVE_OUT': outPath,
            'JVE_VOICE': voice ?? '',
            'JVE_RATE': '${((rate - 1) * 8).round().clamp(-10, 10)}',
          },
        );
        if (r.exitCode != 0 || !File(outPath).existsSync()) throw VideoEngineException('Speech failed: ${r.stderr}');
        return outPath;
      }
      if (Platform.isMacOS) {
        final aiff = outPath.replaceAll(RegExp(r'\.wav$'), '.aiff');
        final r = await Process.run('say', [
          if (voice != null) ...['-v', voice],
          '-r',
          '${(175 * rate).round()}',
          '-o',
          aiff,
          '-f',
          tmp.path,
        ]);
        if (r.exitCode != 0) throw VideoEngineException('Speech failed: ${r.stderr}');
        return aiff;
      }
      final r = await Process.run('espeak-ng', [
        if (voice != null) ...['-v', voice],
        '-s',
        '${(175 * rate).round()}',
        '-w',
        outPath,
        '-f',
        tmp.path,
      ]);
      if (r.exitCode != 0) throw VideoEngineException('Speech failed: ${r.stderr}');
      return outPath;
    } on ProcessException {
      throw const VideoEngineException('No text-to-speech engine found on this computer');
    } finally {
      if (tmp.existsSync()) tmp.deleteSync();
    }
  }

  /// Offline dictation of a 16 kHz mono WAV (Windows only): phrases with
  /// times relative to the file's start. [onProgress] gets 0..1.
  static Future<List<CaptionSegment>> recognize(
    String wavPath,
    int durationUs, {
    String? language,
    void Function(double)? onProgress,
    Completer<void>? cancel,
  }) async {
    if (!Platform.isWindows) {
      throw const VideoEngineException('Captions on this computer need an online or model-based recogniser (not yet)');
    }
    final process = await Process.start(
      'powershell',
      [
        '-NoProfile',
        '-NonInteractive',
        '-ExecutionPolicy',
        'Bypass',
        '-Command',
        r'''
Add-Type -AssemblyName System.Speech
$all = [System.Speech.Recognition.SpeechRecognitionEngine]::InstalledRecognizers()
if ($all.Count -eq 0) { Write-Error 'No speech recogniser installed'; exit 2 }
$info = $all | Where-Object { $_.Culture.Name -eq $env:JVE_LANG } | Select-Object -First 1
if (-not $info) { $info = $all | Where-Object { $_.Culture.TwoLetterISOLanguageName -eq ($env:JVE_LANG -split '-')[0] } | Select-Object -First 1 }
if (-not $info) { $info = $all[0] }
$r = New-Object System.Speech.Recognition.SpeechRecognitionEngine($info)
$r.LoadGrammar((New-Object System.Speech.Recognition.DictationGrammar))
$r.SetInputToWaveFile($env:JVE_WAV)
# Continuous recognition reports positions from the start of the file.
Register-ObjectEvent -InputObject $r -EventName SpeechRecognized -SourceIdentifier jveRec | Out-Null
Register-ObjectEvent -InputObject $r -EventName RecognizeCompleted -SourceIdentifier jveDone | Out-Null
$r.RecognizeAsync([System.Speech.Recognition.RecognizeMode]::Multiple)
while ($true) {
  $e = Wait-Event -Timeout 120
  if (-not $e) { break }
  $id = $e.SourceIdentifier
  if ($id -eq 'jveRec') {
    $res = $e.SourceEventArgs.Result
    [Console]::Out.WriteLine(("{0}`t{1}`t{2}" -f [int]$res.Audio.AudioPosition.TotalMilliseconds, [int]$res.Audio.Duration.TotalMilliseconds, $res.Text))
    [Console]::Out.Flush()
  }
  Remove-Event -EventIdentifier $e.EventIdentifier
  if ($id -eq 'jveDone') { break }
}
Unregister-Event jveRec
Unregister-Event jveDone
$r.Dispose()
''',
      ],
      environment: {'JVE_WAV': wavPath, 'JVE_LANG': language ?? '', 'JVE_DUR_MS': '${durationUs ~/ 1000}'},
    );
    unawaited(cancel?.future.then((_) => process.kill()));
    final segments = <CaptionSegment>[];
    final errors = StringBuffer();
    final err = process.stderr.transform(utf8.decoder).listen(errors.write);
    await for (final line in process.stdout.transform(utf8.decoder).transform(const LineSplitter())) {
      final parts = line.split('\t');
      if (parts.length < 3) continue;
      final start = int.tryParse(parts[0]) ?? 0;
      final length = int.tryParse(parts[1]) ?? 0;
      final text = parts.sublist(2).join(' ').trim();
      if (text.isEmpty) continue;
      segments.add(CaptionSegment(startUs: start * 1000, endUs: (start + length) * 1000, text: text));
      if (durationUs > 0) onProgress?.call(((start + length) * 1000 / durationUs).clamp(0.0, 1.0));
    }
    final code = await process.exitCode;
    await err.cancel();
    if (cancel?.isCompleted ?? false) throw const AnalysisCancelled();
    if (code != 0 && segments.isEmpty) {
      throw VideoEngineException('Speech recognition failed: ${errors.toString().trim()}');
    }
    return segments;
  }
}
