import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

/// A plain JS object with [fields] (null values are left out).
JSObject jsObject(Map<String, JSAny?> fields) {
  final o = JSObject();
  fields.forEach((k, v) {
    if (v != null) o.setProperty(k.toJS, v);
  });
  return o;
}

/// Whether the browser has a global named [name] (feature detection).
bool hasGlobal(String name) => globalContext.has(name);

/// A copy of the bytes of an ArrayBuffer or ArrayBufferView.
Uint8List bytesOf(JSObject source) {
  if (source.instanceOfString('ArrayBuffer')) {
    return Uint8List.fromList((source as JSArrayBuffer).toDart.asUint8List());
  }
  final buffer = source.getProperty<JSArrayBuffer>('buffer'.toJS).toDart;
  final offset = source.getProperty<JSNumber>('byteOffset'.toJS).toDartInt;
  final length = source.getProperty<JSNumber>('byteLength'.toJS).toDartInt;
  return Uint8List.fromList(Uint8List.view(buffer, offset, length));
}

/// A Blob of [bytes].
web.Blob bytesBlob(Uint8List bytes, [String type = '']) =>
    web.Blob(<JSAny>[bytes.toJS].toJS, web.BlobPropertyBag(type: type));

/// Waits for [type] on [target]; fails on [errorType] or after [timeout].
Future<void> nextEvent(
  web.EventTarget target,
  String type, {
  String? errorType = 'error',
  Duration timeout = const Duration(seconds: 15),
}) {
  final done = Completer<void>();
  late final JSFunction ok;
  late final JSFunction bad;
  Timer? timer;
  void cleanUp() {
    timer?.cancel();
    target.removeEventListener(type, ok);
    if (errorType != null) target.removeEventListener(errorType, bad);
  }

  ok = ((web.Event _) {
    cleanUp();
    if (!done.isCompleted) done.complete();
  }).toJS;
  bad = ((web.Event _) {
    cleanUp();
    if (!done.isCompleted) done.completeError(StateError('$type failed'));
  }).toJS;
  target.addEventListener(type, ok);
  if (errorType != null) target.addEventListener(errorType, bad);
  timer = Timer(timeout, () {
    cleanUp();
    if (!done.isCompleted) done.completeError(TimeoutException('No $type', timeout));
  });
  return done.future;
}

// -----------------------------------------------------------------------------
// WebCodecs (declared here: package:web lacks the audio half)
// -----------------------------------------------------------------------------

/// Whether WebCodecs can encode video here.
bool get canEncodeVideo => hasGlobal('VideoEncoder') && hasGlobal('VideoFrame');

/// Whether WebCodecs can decode video here.
bool get canDecodeVideo => hasGlobal('VideoDecoder') && hasGlobal('EncodedVideoChunk');

@JS('VideoDecoder')
extension type VideoDecoderJs._(JSObject _) implements JSObject {
  external factory VideoDecoderJs(JSObject init);
  external static JSPromise<JSObject> isConfigSupported(JSObject config);
  external void configure(JSObject config);
  external void decode(JSObject chunk);
  external JSPromise<JSAny?> flush();
  external void reset();
  external void close();
  external int get decodeQueueSize;
  external String get state;
  external void addEventListener(String type, JSFunction listener);
}

@JS('VideoEncoder')
extension type VideoEncoderJs._(JSObject _) implements JSObject {
  external factory VideoEncoderJs(JSObject init);
  external static JSPromise<JSObject> isConfigSupported(JSObject config);
  external void configure(JSObject config);
  external void encode(JSObject frame, [JSObject options]);
  external JSPromise<JSAny?> flush();
  external void close();
  external int get encodeQueueSize;
  external String get state;
  external void addEventListener(String type, JSFunction listener);
}

@JS('AudioEncoder')
extension type AudioEncoderJs._(JSObject _) implements JSObject {
  external factory AudioEncoderJs(JSObject init);
  external static JSPromise<JSObject> isConfigSupported(JSObject config);
  external void configure(JSObject config);
  external void encode(JSObject data);
  external JSPromise<JSAny?> flush();
  external void close();
  external int get encodeQueueSize;
  external String get state;
  external void addEventListener(String type, JSFunction listener);
}

@JS('VideoFrame')
extension type VideoFrameJs._(JSObject _) implements JSObject {
  external factory VideoFrameJs(JSObject source, [JSObject init]);
  external int get codedWidth;
  external int get codedHeight;
  external int get displayWidth;
  external int get displayHeight;
  external double? get timestamp;
  external VideoFrameJs clone();
  external void close();
}

@JS('EncodedVideoChunk')
extension type EncodedVideoChunkJs._(JSObject _) implements JSObject {
  external factory EncodedVideoChunkJs(JSObject init);
}

@JS('AudioData')
extension type AudioDataJs._(JSObject _) implements JSObject {
  external factory AudioDataJs(JSObject init);
  external void close();
}

/// An EncodedVideoChunk or EncodedAudioChunk from an encoder.
extension type EncodedChunkJs._(JSObject _) implements JSObject {
  external String get type;
  external double get timestamp;
  external double? get duration;
  external int get byteLength;
  external void copyTo(JSObject destination);

  Uint8List bytes() {
    final out = JSUint8Array.withLength(byteLength);
    copyTo(out);
    return out.toDart;
  }
}

/// `decoderConfig.description` of encoder output metadata, if any.
Uint8List? decoderDescription(JSObject? metadata) {
  final config = metadata?.getProperty<JSObject?>('decoderConfig'.toJS);
  final description = config?.getProperty<JSObject?>('description'.toJS);
  return description == null ? null : bytesOf(description);
}

/// Whether a `isConfigSupported` result says yes.
bool isSupported(JSObject support) => support.getProperty<JSBoolean?>('supported'.toJS)?.toDart ?? false;
