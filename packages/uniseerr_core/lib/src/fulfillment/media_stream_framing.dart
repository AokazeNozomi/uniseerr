import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../errors/domain_errors.dart';

/// Frame tag for a media payload chunk (`1-byte tag + uint32be length + data`).
const int mediaStreamDataFrame = 0x00;

/// Frame tag for a mid-stream error (`1-byte tag + uint32be length + UTF-8 JSON`).
const int mediaStreamErrorFrame = 0x01;

/// Frame tag for clean end-of-stream (`1-byte tag + uint64be totalBytes`).
const int mediaStreamEndFrame = 0x02;

/// Maximum payload size allowed in a single data frame (16 MiB).
const int maxMediaStreamDataFrameBytes = 16 * 1024 * 1024;

/// Maximum JSON payload size allowed in a single error frame (64 KiB).
const int maxMediaStreamErrorFrameBytes = 64 * 1024;

/// Response header identifying the framing protocol for `/rpc/v1/media/stream`.
const String mediaStreamFramingHeader = 'x-media-stream-framing';

/// Current framing protocol version for `/rpc/v1/media/stream`.
const String mediaStreamFramingVersion = 'tagged-v1';

/// Response header carrying the upstream payload's declared Content-Length when
/// the HTTP body uses tagged framing.
const String mediaStreamContentLengthHeader = 'x-media-content-length';

/// Encodes a single data frame for [chunk].
///
/// Throws [ArgumentError] if [chunk] exceeds [maxMediaStreamDataFrameBytes].
Uint8List encodeMediaStreamDataFrame(List<int> chunk) {
  if (chunk.length > maxMediaStreamDataFrameBytes) {
    throw ArgumentError.value(
      chunk.length,
      'chunk.length',
      'Must not exceed $maxMediaStreamDataFrameBytes bytes.',
    );
  }
  final frame = Uint8List(5 + chunk.length);
  ByteData.sublistView(frame, 0, 5)
    ..setUint8(0, mediaStreamDataFrame)
    ..setUint32(1, chunk.length, Endian.big);
  frame.setRange(5, frame.length, chunk);
  return frame;
}

/// Encodes [chunk] into one or more data frames each bounded by
/// [maxMediaStreamDataFrameBytes]. Empty chunks yield no frames.
Iterable<Uint8List> encodeMediaStreamDataFrames(List<int> chunk) sync* {
  if (chunk.isEmpty) {
    return;
  }
  if (chunk.length <= maxMediaStreamDataFrameBytes) {
    yield encodeMediaStreamDataFrame(chunk);
    return;
  }
  for (var offset = 0; offset < chunk.length;) {
    final sliceLength = min(
      maxMediaStreamDataFrameBytes,
      chunk.length - offset,
    );
    final slice = chunk is Uint8List
        ? Uint8List.sublistView(chunk, offset, offset + sliceLength)
        : chunk.sublist(offset, offset + sliceLength);
    yield encodeMediaStreamDataFrame(slice);
    offset += sliceLength;
  }
}

/// Encodes a mid-stream structured error frame containing
/// `{"statusCode": ..., "error": {"code": ..., "message": ...}}`.
///
/// Truncates overly long [message] values on a valid UTF-16 boundary so the
/// encoded JSON always stays within [maxMediaStreamErrorFrameBytes].
Uint8List encodeMediaStreamErrorFrame({
  required int statusCode,
  required String code,
  required String message,
}) {
  final jsonBytes = _encodeBoundedErrorJson(
    statusCode: statusCode,
    code: code,
    message: message,
  );
  final frame = Uint8List(5 + jsonBytes.length);
  ByteData.sublistView(frame, 0, 5)
    ..setUint8(0, mediaStreamErrorFrame)
    ..setUint32(1, jsonBytes.length, Endian.big);
  frame.setRange(5, frame.length, jsonBytes);
  return frame;
}

/// Encodes the end-of-stream frame with the total number of unframed payload
/// bytes emitted.
Uint8List encodeMediaStreamEndFrame(int totalBytes) {
  if (totalBytes < 0) {
    throw ArgumentError.value(
      totalBytes,
      'totalBytes',
      'Must be non-negative.',
    );
  }
  final frame = Uint8List(9);
  ByteData.sublistView(frame, 0, 9)
    ..setUint8(0, mediaStreamEndFrame)
    ..setUint64(1, totalBytes, Endian.big);
  return frame;
}

/// Decoded mid-stream error frame payload ready for `mapError`.
@immutable
final class MediaStreamErrorFrame {
  const MediaStreamErrorFrame({
    required this.statusCode,
    required this.rawBody,
  });

  final int statusCode;
  final String rawBody;
}

/// Validates and parses a decoded [mediaStreamErrorFrame] payload.
MediaStreamErrorFrame parseMediaStreamErrorFrame(
  Uint8List payload, {
  required String serviceName,
}) {
  final String rawBody;
  try {
    rawBody = utf8.decode(payload, allowMalformed: false);
  } on FormatException {
    throw UpstreamError(
      '$serviceName returned malformed media stream error frame.',
    );
  }
  final Object? decoded;
  try {
    decoded = jsonDecode(rawBody);
  } on FormatException {
    throw UpstreamError(
      '$serviceName returned malformed media stream error frame.',
    );
  }
  if (decoded is! Map) {
    throw UpstreamError(
      '$serviceName returned malformed media stream error frame.',
    );
  }
  final statusCode = decoded['statusCode'];
  if (statusCode is! int || statusCode < 400 || statusCode > 599) {
    throw UpstreamError(
      '$serviceName returned malformed media stream error frame.',
    );
  }
  if (decoded['error'] is! Map) {
    throw UpstreamError(
      '$serviceName returned malformed media stream error frame.',
    );
  }
  return MediaStreamErrorFrame(statusCode: statusCode, rawBody: rawBody);
}

/// Incremental pull-based reader for `tagged-v1` framed media streams that
/// enforces a single deadline without buffering the full stream.
final class MediaStreamFrameReader {
  MediaStreamFrameReader(
    Stream<List<int>> stream, {
    required this.deadline,
    required this.timeoutMessage,
    DateTime Function()? clock,
  }) : _iterator = StreamIterator<List<int>>(stream),
       _clock = clock ?? DateTime.now;

  final StreamIterator<List<int>> _iterator;
  final DateTime deadline;
  final String timeoutMessage;
  final DateTime Function() _clock;

  Uint8List _buffer = Uint8List(0);
  int _offset = 0;
  bool _eof = false;
  bool _streamSubscribed = false;

  /// Whether the underlying stream iterator has started listening.
  bool get streamSubscribed => _streamSubscribed;

  /// Reads the next frame tag byte, or `null` on clean EOF at a frame boundary.
  Future<int?> readTag() async {
    final hasData = await _fillBuffer();
    if (!hasData) {
      return null;
    }
    return _buffer[_offset++];
  }

  /// Reads a big-endian unsigned 32-bit integer, throwing [UpstreamError] on
  /// premature EOF or timeout.
  Future<int> readUint32BigEndian({required String eofMessage}) async {
    final bytes = await readExactBytes(4, eofMessage: eofMessage);
    return ByteData.sublistView(bytes).getUint32(0, Endian.big);
  }

  /// Reads a big-endian unsigned 64-bit integer, throwing [UpstreamError] on
  /// premature EOF, timeout, or values exceeding signed 64-bit range.
  Future<int> readUint64BigEndian({required String eofMessage}) async {
    final bytes = await readExactBytes(8, eofMessage: eofMessage);
    final value = ByteData.sublistView(bytes).getUint64(0, Endian.big);
    if (value < 0) {
      throw UpstreamError(eofMessage);
    }
    return value;
  }

  /// Reads exactly [count] bytes into a newly allocated [Uint8List].
  Future<Uint8List> readExactBytes(
    int count, {
    required String eofMessage,
  }) async {
    final out = Uint8List(count);
    var written = 0;
    await pipeExactBytes(count, (slice) {
      out.setRange(written, written + slice.length, slice);
      written += slice.length;
    }, eofMessage: eofMessage);
    return out;
  }

  /// Streams exactly [count] bytes to [onSlice] in bounded slices without
  /// allocating an extra whole-frame buffer.
  Future<void> pipeExactBytes(
    int count,
    FutureOr<void> Function(Uint8List slice) onSlice, {
    required String eofMessage,
  }) async {
    var remaining = count;
    while (remaining > 0) {
      final hasData = await _fillBuffer();
      if (!hasData) {
        throw UpstreamError(eofMessage);
      }
      final available = _buffer.length - _offset;
      final take = min(remaining, available);
      final slice = Uint8List.sublistView(_buffer, _offset, _offset + take);
      await onSlice(slice);
      _offset += take;
      remaining -= take;
    }
  }

  /// Cancels the underlying stream iterator, ignoring cancellation errors.
  Future<void> cancel() async {
    try {
      await _iterator.cancel();
    } on Object {
      // Ignore cancellation errors during cleanup.
    }
  }

  Future<bool> _fillBuffer() async {
    if (_offset < _buffer.length) {
      return true;
    }
    if (_eof) {
      return false;
    }
    while (true) {
      final remaining = deadline.difference(_clock());
      if (remaining <= Duration.zero) {
        throw UpstreamError(timeoutMessage);
      }
      _streamSubscribed = true;
      final bool hasNext;
      try {
        hasNext = await _iterator.moveNext().timeout(remaining);
      } on TimeoutException {
        throw UpstreamError(timeoutMessage);
      }
      if (!hasNext) {
        _eof = true;
        _buffer = Uint8List(0);
        _offset = 0;
        return false;
      }
      if (_clock().isAfter(deadline)) {
        throw UpstreamError(timeoutMessage);
      }
      final chunk = _iterator.current;
      if (chunk.isEmpty) {
        continue;
      }
      _buffer = chunk is Uint8List ? chunk : Uint8List.fromList(chunk);
      _offset = 0;
      return true;
    }
  }
}

Uint8List _encodeBoundedErrorJson({
  required int statusCode,
  required String code,
  required String message,
}) {
  Uint8List encode(String errorCode, String errorMessage) {
    return Uint8List.fromList(
      utf8.encode(
        jsonEncode(<String, Object?>{
          'statusCode': statusCode,
          'error': <String, Object?>{
            'code': errorCode,
            'message': errorMessage,
          },
        }),
      ),
    );
  }

  final full = encode(code, message);
  if (full.length <= maxMediaStreamErrorFrameBytes) {
    return full;
  }

  final emptyMessage = encode(code, '');
  if (emptyMessage.length > maxMediaStreamErrorFrameBytes) {
    return encode('upstream_error', 'Media stream failed.');
  }

  var low = 0;
  var high = message.length;
  var best = emptyMessage;
  while (low <= high) {
    final rawMid = (low + high) >> 1;
    var split = rawMid;
    if (split > 0 && split < message.length) {
      final unit = message.codeUnitAt(split - 1);
      if (unit >= 0xD800 && unit <= 0xDBFF) {
        split -= 1;
      }
    }
    final candidate = encode(code, message.substring(0, split));
    if (candidate.length <= maxMediaStreamErrorFrameBytes) {
      best = candidate;
      low = rawMid + 1;
    } else {
      high = split - 1;
    }
  }
  return best;
}
