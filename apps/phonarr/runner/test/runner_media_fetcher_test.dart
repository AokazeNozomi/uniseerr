import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:phonarr_runner/phonarr_runner.dart';
import 'package:test/test.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

void main() {
  test('accepts supported raster magic bytes and ignores bogus upstream Content-Type', () async {
    final samples = <String, Uint8List>{
      'image/jpeg': Uint8List.fromList(<int>[0xFF, 0xD8, 0xFF, 0xE0, 0x00]),
      'image/png': Uint8List.fromList(<int>[
        0x89,
        0x50,
        0x4E,
        0x47,
        0x0D,
        0x0A,
        0x1A,
        0x0A,
        0x00,
      ]),
      'image/webp': Uint8List.fromList(<int>[
        0x52,
        0x49,
        0x46,
        0x46,
        0x04,
        0x00,
        0x00,
        0x00,
        0x57,
        0x45,
        0x42,
        0x50,
      ]),
      'image/gif': Uint8List.fromList(utf8.encode('GIF89a\x01\x00')),
      'image/bmp': Uint8List.fromList(<int>[
        0x42,
        0x4D,
        0x00,
        0x00,
        0x00,
        0x00,
      ]),
    };

    for (final entry in samples.entries) {
      final executor = OutboundHttpExecutor(
        directClient: MockClient((_) async {
          return http.Response.bytes(
            entry.value,
            200,
            headers: const <String, String>{'content-type': 'text/plain'},
          );
        }),
      );
      final fetcher = RunnerMediaFetcher(
        httpExecutor: executor,
        maxAllowedBytes: RunnerRpcServer.defaultMaxMediaFetchBytes,
      );

      final response = await fetcher.fetch(
        const RunnerFetchMediaRequest(
          url: 'https://img.cdn.example.com/cover',
          allowedHosts: <String>['*.cdn.example.com'],
          maxBytes: 1024,
          requireRasterImage: true,
        ),
      );
      expect(response.contentType, equals(entry.key));
      expect(response.sizeBytes, equals(entry.value.length));
      expect(base64Decode(response.base64Bytes), equals(entry.value));
      executor.close();
    }

    expect(
      detectRasterImageContentType(utf8.encode('GIF87a\x01\x00')),
      equals('image/gif'),
    );
  });

  test(
    'rejects SVG, HTML, XML, and PDF when requireRasterImage is true',
    () async {
      final payloads = <String>[
        '<svg xmlns="http://www.w3.org/2000/svg"></svg>',
        '<!DOCTYPE html><html><body>hi</body></html>',
        '<?xml version="1.0"?><root/>',
        '%PDF-1.7\n',
      ];

      for (final payload in payloads) {
        final executor = OutboundHttpExecutor(
          directClient: MockClient((_) async {
            return http.Response.bytes(
              utf8.encode(payload),
              200,
              headers: const <String, String>{'content-type': 'image/png'},
            );
          }),
        );
        final fetcher = RunnerMediaFetcher(
          httpExecutor: executor,
          maxAllowedBytes: RunnerRpcServer.defaultMaxMediaFetchBytes,
        );

        await expectLater(
          fetcher.fetch(
            const RunnerFetchMediaRequest(
              url: 'https://img.cdn.example.com/cover.png',
              allowedHosts: <String>['*.cdn.example.com'],
              maxBytes: 4096,
              requireRasterImage: true,
            ),
          ),
          throwsA(isA<UnsupportedMediaTypeError>()),
          reason: 'Expected payload "$payload" to be rejected',
        );
        executor.close();
      }
    },
  );

  test(
    'fails closed on empty allowedHosts, loopback URL, and invalid maxBytes',
    () async {
      final executor = OutboundHttpExecutor();
      addTearDown(executor.close);
      final fetcher = RunnerMediaFetcher(
        httpExecutor: executor,
        maxAllowedBytes: RunnerRpcServer.defaultMaxMediaFetchBytes,
      );

      await expectLater(
        fetcher.fetch(
          const RunnerFetchMediaRequest(
            url: 'https://img.cdn.example.com/cover.png',
            allowedHosts: <String>[],
            maxBytes: 1024,
          ),
        ),
        throwsA(isA<ForbiddenError>()),
      );

      await expectLater(
        fetcher.fetch(
          const RunnerFetchMediaRequest(
            url: 'http://127.0.0.1:8080/internal.png',
            allowedHosts: <String>['127.0.0.1'],
            maxBytes: 1024,
          ),
        ),
        throwsA(isA<ValidationError>()),
      );

      await expectLater(
        fetcher.fetch(
          const RunnerFetchMediaRequest(
            url: 'http://127.0.0.1:8080/internal.png',
            allowedHosts: <String>['img.cdn.example.com'],
            maxBytes: 1024,
          ),
        ),
        throwsA(isA<ForbiddenError>()),
      );

      await expectLater(
        fetcher.fetch(
          const RunnerFetchMediaRequest(
            url: 'https://img.cdn.example.com/cover.png',
            allowedHosts: <String>['*.cdn.example.com'],
            maxBytes: 0,
          ),
        ),
        throwsA(isA<ValidationError>()),
      );

      expect(
        RunnerMediaFetcher.defaultMaxAllowedBytes,
        equals(64 * 1024 * 1024),
      );
      expect(fetcher.maxAllowedBytes, equals(256 * 1024 * 1024));
      await expectLater(
        fetcher.fetch(
          RunnerFetchMediaRequest(
            url: 'https://img.cdn.example.com/cover.png',
            allowedHosts: const <String>['*.cdn.example.com'],
            maxBytes: fetcher.maxAllowedBytes + 1,
          ),
        ),
        throwsA(isA<ValidationError>()),
      );
    },
  );

  test('rejects responses exceeding maxBytes', () async {
    final executor = OutboundHttpExecutor(
      directClient: MockClient((_) async {
        return http.Response.bytes(Uint8List(2048), 200);
      }),
    );
    addTearDown(executor.close);
    final fetcher = RunnerMediaFetcher(httpExecutor: executor);

    await expectLater(
      fetcher.fetch(
        const RunnerFetchMediaRequest(
          url: 'https://img.cdn.example.com/large.bin',
          allowedHosts: <String>['*.cdn.example.com'],
          maxBytes: 1024,
        ),
      ),
      throwsA(isA<UpstreamError>()),
    );
  });
}
