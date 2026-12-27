import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';
import 'package:uniseerr_core/arr_runner.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

void main() {
  group('host_policy & url_policy IPv6 and port handling', () {
    test('accepts public IPv6 literals (bracketed and unbracketed) and rejects non-public/port/zone variants', () {
      const publicIpv6 = '2606:2800:220:1:248:1893:25c8:1946';
      final normalized = normalizeAllowedHosts(<String>[
        'Example.COM.',
        publicIpv6,
        '[$publicIpv6]',
        '*.cdn.example.com',
      ]);
      expect(normalized, <String>[
        'example.com',
        publicIpv6,
        '*.cdn.example.com',
      ]);
      expect(hostAllowed('[$publicIpv6]', normalized), isTrue);
      expect(hostAllowed(publicIpv6, normalized), isTrue);
      expect(hostAllowed('img.cdn.example.com', normalized), isTrue);
      expect(hostAllowed('notexample.com', normalized), isFalse);

      final canonical = canonicalizeAllowedHosts(<String>[
        '',
        '  ',
        'z.example.com',
        '[$publicIpv6]',
        'a.example.com',
      ]);
      expect(canonical, <String>[publicIpv6, 'a.example.com', 'z.example.com']);

      for (final invalid in <String>[
        '::1',
        '[::1]',
        'fe80::1',
        'fd00::1',
        '::ffff:127.0.0.1',
        '$publicIpv6%eth0',
        'example.com:443',
        '1.1.1.1:8080',
        '[$publicIpv6]:443',
        'localhost',
        '*.local',
        '*',
        'bad/path.example.com',
        'bad\\path.example.com',
        'user@example.com',
        'bad\n.example.com',
      ]) {
        expect(
          () => normalizeAllowedHosts(<String>[invalid]),
          throwsA(isA<ValidationError>()),
          reason: 'Should reject "$invalid"',
        );
      }

      for (final badProxy in <String>[
        'http://127.0.0.1.:8080',
        'http://127.1:8080',
        'http://0177.0.0.1:8080',
        'http://0x7f.0.0.1:8080',
        'http://1.1.1.1.:8080',
      ]) {
        expect(
          () => validateProxyUri(badProxy),
          throwsA(isA<ForbiddenError>()),
          reason: 'validateProxyUri should reject "$badProxy"',
        );
      }
    });
  });

  group('OutboundHttpExecutor validation', () {
    test(
      'rejects invalid HTTP methods and unsafe redirect locations',
      () async {
        final mockClient = MockClient((request) async {
          if (request.url.path == '/crlf') {
            return http.Response(
              '',
              302,
              headers: <String, String>{
                'location': 'https://example.com/ok\r\nX-Test: 1',
              },
            );
          }
          if (request.url.path == '/backslash') {
            return http.Response(
              '',
              302,
              headers: <String, String>{
                'location': r'https://example.com\evil',
              },
            );
          }
          return http.Response('ok', 200);
        });

        final executor = OutboundHttpExecutor(directClient: mockClient);
        addTearDown(executor.close);

        for (final badMethod in <String>[
          '',
          '   ',
          'GET POST',
          'GET\r\nX: 1',
        ]) {
          await expectLater(
            executor.execute(
              url: 'https://example.com/ok',
              method: badMethod,
              allowedHosts: const <String>['example.com'],
              jpProxyPolicy: JpProxyPolicy.never,
              maxBytes: 1024,
            ),
            throwsA(isA<ValidationError>()),
            reason: 'Should reject HTTP method "$badMethod"',
          );
        }

        await expectLater(
          executor.execute(
            url: 'https://example.com/crlf',
            allowedHosts: const <String>['example.com'],
            jpProxyPolicy: JpProxyPolicy.never,
            maxBytes: 1024,
          ),
          throwsA(isA<ForbiddenError>()),
        );
        await expectLater(
          executor.execute(
            url: 'https://example.com/backslash',
            allowedHosts: const <String>['example.com'],
            jpProxyPolicy: JpProxyPolicy.never,
            maxBytes: 1024,
          ),
          throwsA(isA<ForbiddenError>()),
        );
      },
    );

    test('returns 3xx directly when followRedirects is false', () async {
      var requests = 0;
      final mockClient = MockClient((request) async {
        requests += 1;
        if (request.url.path == '/redirect') {
          return http.Response(
            'redirecting',
            302,
            headers: const <String, String>{
              'location': 'https://example.com/final',
            },
          );
        }
        return http.Response('arrived', 200);
      });
      final executor = OutboundHttpExecutor(directClient: mockClient);
      addTearDown(executor.close);

      final response = await executor.execute(
        url: 'https://example.com/redirect',
        allowedHosts: const <String>['example.com'],
        jpProxyPolicy: JpProxyPolicy.never,
        maxBytes: 1024,
        followRedirects: false,
      );
      expect(response.statusCode, 302);
      expect(response.finalUrl, 'https://example.com/redirect');
      expect(response.headers['location'], 'https://example.com/final');
      expect(requests, 1);

      final followed = await executor.execute(
        url: 'https://example.com/redirect',
        allowedHosts: const <String>['example.com'],
        jpProxyPolicy: JpProxyPolicy.never,
        maxBytes: 1024,
      );
      expect(followed.statusCode, 200);
      expect(followed.finalUrl, 'https://example.com/final');
      expect(requests, 3);
    });

    test('drains late responses after send timeout and masks cancel errors on body limit', () async {
      var lateCancelled = false;
      final lateController = StreamController<List<int>>(
        onCancel: () {
          lateCancelled = true;
        },
      );
      addTearDown(lateController.close);
      final lateClient = _CallbackClient((_) async {
        await Future<void>.delayed(const Duration(milliseconds: 60));
        return http.StreamedResponse(
          http.ByteStream(lateController.stream),
          200,
        );
      });
      final timeoutExecutor = OutboundHttpExecutor(
        directClient: lateClient,
        timeout: const Duration(milliseconds: 20),
      );
      addTearDown(timeoutExecutor.close);
      await expectLater(
        timeoutExecutor.execute(
          url: 'https://example.com/slow',
          allowedHosts: const <String>['example.com'],
          jpProxyPolicy: JpProxyPolicy.never,
          maxBytes: 1024,
        ),
        throwsA(isA<UpstreamError>()),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(lateCancelled, isTrue);

      final cancelErrorController = StreamController<List<int>>(
        onCancel: () => throw StateError('cancel failed'),
      );
      addTearDown(
        () => cancelErrorController.close().catchError((Object _) {}),
      );
      cancelErrorController.add(List<int>.filled(64, 0x41));
      final cancelErrorClient = _CallbackClient((_) async {
        return http.StreamedResponse(
          http.ByteStream(cancelErrorController.stream),
          200,
        );
      });
      final sizeExecutor = OutboundHttpExecutor(
        directClient: cancelErrorClient,
      );
      addTearDown(sizeExecutor.close);
      await expectLater(
        sizeExecutor.execute(
          url: 'https://example.com/big',
          allowedHosts: const <String>['example.com'],
          jpProxyPolicy: JpProxyPolicy.never,
          maxBytes: 16,
        ),
        throwsA(
          isA<UpstreamError>().having(
            (error) => error.message,
            'message',
            contains('maximum allowed size'),
          ),
        ),
      );
    });
  });

  group('zip_preflight & bounded extraction', () {
    test('rejects encrypted, non-regular POSIX mode, and duplicate case-insensitive entries', () {
      expect(
        () => preflightZipCentralDirectory(
          _buildSyntheticZip(<_ZipSpec>[
            const _ZipSpec(
              filename: 'secret.txt',
              payload: <int>[1, 2],
              uncompressedSize: 2,
              generalPurposeBitFlag: 0x1,
            ),
          ]),
          maxEntries: 10,
          maxUncompressedBytes: 1024,
        ),
        throwsA(isA<ForbiddenError>()),
      );

      expect(
        () => preflightZipCentralDirectory(
          _buildSyntheticZip(<_ZipSpec>[
            const _ZipSpec(
              filename: 'fifo',
              payload: <int>[],
              uncompressedSize: 0,
              externalFileAttributes: 0x11A40000,
            ),
          ]),
          maxEntries: 10,
          maxUncompressedBytes: 1024,
        ),
        throwsA(isA<ForbiddenError>()),
      );

      expect(
        () => preflightZipCentralDirectory(
          _buildSyntheticZip(<_ZipSpec>[
            const _ZipSpec(
              filename: 'Manifest.json',
              payload: <int>[1],
              uncompressedSize: 1,
            ),
            const _ZipSpec(
              filename: 'manifest.json',
              payload: <int>[2],
              uncompressedSize: 1,
            ),
          ]),
          maxEntries: 10,
          maxUncompressedBytes: 1024,
        ),
        throwsA(isA<ValidationError>()),
      );
    });

    test('BoundedMemoryOutputStream enforces quota and preserves buffer on subset/back-reference', () {
      final stream = BoundedMemoryOutputStream(remainingBytes: 10);
      stream.writeBytes(utf8.encode('abc'));
      stream.writeBackReference(3, 3);
      expect(utf8.decode(stream.subset(0, 6)), 'abcabc');
      expect(utf8.decode(stream.takeBytes()), 'abcabc');

      final tight = BoundedMemoryOutputStream(remainingBytes: 4);
      tight.writeBytes(const <int>[1, 2, 3]);
      expect(
        () => tight.writeBytes(const <int>[4, 5]),
        throwsA(isA<ValidationError>()),
      );

      // Multi-MiB DEFLATE-style back-references complete cleanly in O(N).
      const totalBytes = 4 * 1024 * 1024;
      final large = BoundedMemoryOutputStream(remainingBytes: totalBytes);
      large.writeBytes(const <int>[1, 2, 3, 4]);
      final watch = Stopwatch()..start();
      for (var written = 4; written < totalBytes;) {
        final chunk = totalBytes - written < 4096 ? totalBytes - written : 4096;
        large.writeBackReference(4, chunk);
        written += chunk;
      }
      watch.stop();
      expect(large.length, totalBytes);
      expect(large.bytesWritten, totalBytes);
      final output = large.takeBytes();
      expect(output.length, totalBytes);
      expect(output.sublist(totalBytes - 4), const <int>[1, 2, 3, 4]);
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));

      // Oversized InputStream length is rejected before materializing bytes.
      final guarded = BoundedMemoryOutputStream(remainingBytes: 16);
      final oversized = _OversizedLengthInputStream(reportedLength: 17);
      expect(
        () => guarded.writeStream(oversized),
        throwsA(isA<ValidationError>()),
      );
      expect(oversized.materialized, isFalse);
    });

    test('extractZipEntriesBounded extracts valid files and enforces cumulative quotas', () {
      final archive = Archive()
        ..addFile(ArchiveFile.string('dir/one.txt', 'hello'))
        ..addFile(ArchiveFile.string('dir/two.txt', 'world'));
      final zipBytes = Uint8List.fromList(ZipEncoder().encode(archive));

      final files = extractZipEntriesBounded(
        zipBytes,
        maxEntries: 10,
        maxUncompressedBytes: 100,
      );
      expect(
        files.keys,
        unorderedEquals(<String>['dir/one.txt', 'dir/two.txt']),
      );
      expect(utf8.decode(files['dir/one.txt']!), 'hello');
      expect(utf8.decode(files['dir/two.txt']!), 'world');

      expect(
        () => extractZipEntriesBounded(
          zipBytes,
          maxEntries: 10,
          maxUncompressedBytes: 5,
        ),
        throwsA(isA<ValidationError>()),
      );
      expect(
        () => extractZipEntriesBounded(
          zipBytes,
          maxEntries: 1,
          maxUncompressedBytes: 100,
        ),
        throwsA(isA<ValidationError>()),
      );
    });
  });
}

final class _ZipSpec {
  const _ZipSpec({
    required this.filename,
    required this.payload,
    required this.uncompressedSize,
    this.generalPurposeBitFlag = 0,
    this.externalFileAttributes = 0x81A40000,
  });

  final String filename;
  final List<int> payload;
  final int uncompressedSize;
  final int generalPurposeBitFlag;
  final int externalFileAttributes;
}

Uint8List _buildSyntheticZip(List<_ZipSpec> entries) {
  final buffer = BytesBuilder(copy: false);
  final centralDirectory = BytesBuilder(copy: false);

  for (final entry in entries) {
    final nameBytes = utf8.encode(entry.filename);
    final localOffset = buffer.length;

    final localHeader = ByteData(30)
      ..setUint32(0, 0x04034B50, Endian.little)
      ..setUint16(4, 20, Endian.little)
      ..setUint16(6, entry.generalPurposeBitFlag, Endian.little)
      ..setUint16(8, 0, Endian.little)
      ..setUint16(10, 0, Endian.little)
      ..setUint16(12, 0, Endian.little)
      ..setUint32(14, 0, Endian.little)
      ..setUint32(18, entry.payload.length, Endian.little)
      ..setUint32(22, entry.uncompressedSize, Endian.little)
      ..setUint16(26, nameBytes.length, Endian.little)
      ..setUint16(28, 0, Endian.little);
    buffer.add(localHeader.buffer.asUint8List());
    buffer.add(nameBytes);
    buffer.add(entry.payload);

    final cdHeader = ByteData(46)
      ..setUint32(0, 0x02014B50, Endian.little)
      ..setUint16(4, 0x0314, Endian.little)
      ..setUint16(6, 20, Endian.little)
      ..setUint16(8, entry.generalPurposeBitFlag, Endian.little)
      ..setUint16(10, 0, Endian.little)
      ..setUint16(12, 0, Endian.little)
      ..setUint16(14, 0, Endian.little)
      ..setUint32(16, 0, Endian.little)
      ..setUint32(20, entry.payload.length, Endian.little)
      ..setUint32(24, entry.uncompressedSize, Endian.little)
      ..setUint16(28, nameBytes.length, Endian.little)
      ..setUint16(30, 0, Endian.little)
      ..setUint16(32, 0, Endian.little)
      ..setUint16(34, 0, Endian.little)
      ..setUint16(36, 0, Endian.little)
      ..setUint32(38, entry.externalFileAttributes, Endian.little)
      ..setUint32(42, localOffset, Endian.little);
    centralDirectory.add(cdHeader.buffer.asUint8List());
    centralDirectory.add(nameBytes);
  }

  final cdOffset = buffer.length;
  final cdBytes = centralDirectory.takeBytes();
  buffer.add(cdBytes);

  final eocd = ByteData(22)
    ..setUint32(0, 0x06054B50, Endian.little)
    ..setUint16(4, 0, Endian.little)
    ..setUint16(6, 0, Endian.little)
    ..setUint16(8, entries.length, Endian.little)
    ..setUint16(10, entries.length, Endian.little)
    ..setUint32(12, cdBytes.length, Endian.little)
    ..setUint32(16, cdOffset, Endian.little)
    ..setUint16(20, 0, Endian.little);
  buffer.add(eocd.buffer.asUint8List());
  return buffer.takeBytes();
}

final class _CallbackClient extends http.BaseClient {
  _CallbackClient(this._handler);

  final Future<http.StreamedResponse> Function(http.BaseRequest request)
  _handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _handler(request);
}

final class _OversizedLengthInputStream extends InputStream {
  _OversizedLengthInputStream({required this.reportedLength})
    : super(byteOrder: ByteOrder.littleEndian);

  final int reportedLength;
  bool materialized = false;

  @override
  int get length => reportedLength;

  @override
  bool get isEOS {
    materialized = true;
    throw StateError('Must not probe EOS when length exceeds quota.');
  }

  @override
  int get position => 0;

  @override
  set position(int v) {}

  @override
  bool open() => true;

  @override
  Future<void> close() async {}

  @override
  void closeSync() {}

  @override
  int readByte() {
    materialized = true;
    throw StateError('Must not read bytes when length exceeds quota.');
  }

  @override
  int readInto(Uint8List into, int at, int count) {
    materialized = true;
    throw StateError('Must not read bytes when length exceeds quota.');
  }

  @override
  void reset() {}

  @override
  void rewind([int length = 1]) {}

  @override
  void setPosition(int v) {}

  @override
  void skip(int length) {}

  @override
  InputStream subset({int? position, int? length, int? bufferSize}) {
    materialized = true;
    throw StateError('Must not materialize bytes when length exceeds quota.');
  }

  @override
  Uint8List toUint8List() {
    materialized = true;
    throw StateError('Must not materialize bytes when length exceeds quota.');
  }
}
