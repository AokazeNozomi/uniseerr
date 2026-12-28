import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';
import 'package:uniseerr_core/arr_runner.dart';
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'test_support.dart';

void main() {
  late Directory tempDirectory;

  setUp(() {
    tempDirectory = createPackageTestTempDir('media_stream_framing_');
  });

  group('media_stream_framing codec & edge cases', () {
    test(
      'truncates oversized UTF-8 error messages safely without corrupting JSON',
      () {
        final hugeMessage = 'あ' * maxMediaStreamErrorFrameBytes;
        final frame = encodeMediaStreamErrorFrame(
          statusCode: 502,
          code: 'upstream_error',
          message: hugeMessage,
        );
        expect(frame[0], mediaStreamErrorFrame);
        final payload = frame.sublist(5);
        expect(
          payload.length,
          lessThanOrEqualTo(maxMediaStreamErrorFrameBytes),
        );
        final parsed = parseMediaStreamErrorFrame(
          payload,
          serviceName: 'test-runner',
        );
        expect(parsed.statusCode, 502);
        final decoded = jsonDecode(parsed.rawBody) as Map<String, Object?>;
        expect(
          (decoded['error'] as Map<String, Object?>)['code'],
          'upstream_error',
        );
      },
    );

    test('truncates oversized UTF-16 surrogate-pair error messages without hanging', () {
      final hugeEmojiMessage = '😀' * 20000;
      final frame = encodeMediaStreamErrorFrame(
        statusCode: 502,
        code: 'upstream_error',
        message: hugeEmojiMessage,
      );
      expect(frame[0], mediaStreamErrorFrame);
      final payload = frame.sublist(5);
      expect(payload.length, lessThanOrEqualTo(maxMediaStreamErrorFrameBytes));
      final parsed = parseMediaStreamErrorFrame(
        payload,
        serviceName: 'test-runner',
      );
      expect(parsed.statusCode, 502);
      final decoded = jsonDecode(parsed.rawBody) as Map<String, Object?>;
      final error = decoded['error'] as Map<String, Object?>;
      expect(error['code'], 'upstream_error');
      final truncated = error['message'] as String;
      expect(truncated.isNotEmpty, isTrue);
      expect(hugeEmojiMessage.startsWith(truncated), isTrue);
    });

    test(
      'rejects missing/mismatched framing header and malformed error frame',
      () async {
        final dest = File(path.join(tempDirectory.path, 'out.bin'));
        final missingHeaderTransport = ArrRunnerRpcTransport(
          baseUrl: 'http://runner.local:8099',
          token: 'tok',
          serviceName: 'test-runner',
          maxResponseBytes: 1024,
          httpClient: MockClient.streaming((_, _) async {
            return http.StreamedResponse(
              Stream<List<int>>.value(const <int>[1, 2, 3]),
              200,
              headers: const <String, String>{
                'content-type': 'application/octet-stream',
              },
            );
          }),
        );
        addTearDown(missingHeaderTransport.close);
        await expectLater(
          missingHeaderTransport.streamMediaToFile(
            const RunnerFetchMediaRequest(
              url: 'https://cdn.example.com/file.bin',
              allowedHosts: <String>['cdn.example.com'],
              maxBytes: 64,
            ),
            dest,
          ),
          throwsA(
            isA<UpstreamError>().having(
              (e) => e.message,
              'message',
              contains('unexpected media stream framing'),
            ),
          ),
        );
        expect(await dest.exists(), isFalse);

        expect(
          () => parseMediaStreamErrorFrame(
            utf8.encode('not-json'),
            serviceName: 'test-runner',
          ),
          throwsA(isA<UpstreamError>()),
        );
      },
    );
  });

  group('End-to-end loopback ArrRunnerRpcServer -> ArrRunnerRpcTransport', () {
    test('propagates chunked upstream response_size_exceeded cleanly with requireRasterImage false and true', () async {
      var mode = 'raw';
      const token = 'loopback-stream-token';
      final validPngHeader = <int>[
        0x89,
        0x50,
        0x4E,
        0x47,
        0x0D,
        0x0A,
        0x1A,
        0x0A,
        0x00,
        0x00,
        0x00,
        0x0D,
        0x49,
        0x48,
        0x44,
        0x52,
      ];
      final rpcServer = ArrRunnerRpcServer(
        runnerToken: token,
        mediaFetcher: RunnerMediaFetcher(
          httpExecutor: OutboundHttpExecutor(
            directClient: _CallbackClient((_) async {
              if (mode == 'raw') {
                return http.StreamedResponse(
                  Stream<List<int>>.fromIterable(<List<int>>[
                    List<int>.filled(10, 0x41),
                    List<int>.filled(10, 0x42),
                    List<int>.filled(10, 0x43),
                  ]),
                  200,
                  headers: const <String, String>{
                    'content-type': 'application/octet-stream',
                  },
                );
              }
              return http.StreamedResponse(
                Stream<List<int>>.fromIterable(<List<int>>[
                  validPngHeader,
                  List<int>.filled(16, 0x55),
                ]),
                200,
                headers: const <String, String>{'content-type': 'image/png'},
              );
            }),
          ),
        ),
        onStageArtifact: (_) async => const StageArtifactResponse(
          stagedId: 'ext_1',
          sha256: 'abc',
          sizeBytes: 3,
        ),
        onDeleteArtifact: (_) async {},
      );
      final server = await rpcServer.start(bindHost: '127.0.0.1', port: 0);
      addTearDown(() => rpcServer.close(force: true));

      final transport = ArrRunnerRpcTransport(
        baseUrl: 'http://127.0.0.1:${server.port}',
        token: token,
        serviceName: 'loopback-runner',
        maxResponseBytes: 1024,
      );
      addTearDown(transport.close);

      final existingDestination = File(
        path.join(tempDirectory.path, 'existing.bin'),
      );
      await existingDestination.writeAsBytes(const <int>[7, 8, 9]);

      // 1. Chunked upstream overflow with requireRasterImage: false.
      await expectLater(
        transport.streamMediaToFile(
          const RunnerFetchMediaRequest(
            url: 'https://cdn.example.com/raw.bin',
            allowedHosts: <String>['cdn.example.com'],
            maxBytes: 24,
            requireRasterImage: false,
          ),
          existingDestination,
        ),
        throwsA(
          isA<UpstreamError>().having(
            (error) => error.code,
            'code',
            'response_size_exceeded',
          ),
        ),
      );
      expect(await existingDestination.readAsBytes(), const <int>[7, 8, 9]);
      expect(
        tempDirectory.listSync().where((e) => e.path.endsWith('.tmp')),
        isEmpty,
      );

      // 2. Chunked upstream overflow after byte 16 with requireRasterImage: true.
      mode = 'raster';
      await expectLater(
        transport.streamMediaToFile(
          const RunnerFetchMediaRequest(
            url: 'https://cdn.example.com/page.png',
            allowedHosts: <String>['cdn.example.com'],
            maxBytes: 24,
            requireRasterImage: true,
          ),
          existingDestination,
        ),
        throwsA(
          isA<UpstreamError>().having(
            (error) => error.code,
            'code',
            'response_size_exceeded',
          ),
        ),
      );
      expect(await existingDestination.readAsBytes(), const <int>[7, 8, 9]);
      expect(
        tempDirectory.listSync().where((e) => e.path.endsWith('.tmp')),
        isEmpty,
      );
    });

    test(
      'fails cleanly and deletes temp file when mediaStreamEndFrame is missing',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.autoCompress = false;
        server.listen((request) async {
          request.response.statusCode = HttpStatus.ok;
          request.response.headers.set(
            'content-type',
            'application/octet-stream',
          );
          request.response.headers.set(
            mediaStreamFramingHeader,
            mediaStreamFramingVersion,
          );
          request.response.add(
            encodeMediaStreamDataFrame(const <int>[1, 2, 3]),
          );
          await request.response.flush();
          await request.response.close();
        });

        final transport = ArrRunnerRpcTransport(
          baseUrl: 'http://127.0.0.1:${server.port}',
          token: 'tok',
          serviceName: 'loopback-runner',
          maxResponseBytes: 1024,
        );
        addTearDown(transport.close);

        final dest = File(path.join(tempDirectory.path, 'truncated.bin'));
        await expectLater(
          transport.streamMediaToFile(
            const RunnerFetchMediaRequest(
              url: 'https://cdn.example.com/file.bin',
              allowedHosts: <String>['cdn.example.com'],
              maxBytes: 64,
            ),
            dest,
          ),
          throwsA(
            isA<UpstreamError>().having(
              (error) => error.message,
              'message',
              contains('end-of-stream frame'),
            ),
          ),
        );
        expect(await dest.exists(), isFalse);
        expect(
          tempDirectory.listSync().where((e) => e.path.endsWith('.tmp')),
          isEmpty,
        );
      },
    );

    test('rejects trailing bytes, duplicate end frame, or error frame after mediaStreamEndFrame', () async {
      final trailingCases = <({String label, List<int> trailing})>[
        (label: 'garbage byte', trailing: const <int>[0xFF]),
        (label: 'duplicate end frame', trailing: encodeMediaStreamEndFrame(3)),
        (
          label: 'trailing error frame',
          trailing: encodeMediaStreamErrorFrame(
            statusCode: 502,
            code: 'upstream_error',
            message: 'late error',
          ),
        ),
      ];

      for (final trailingCase in trailingCases) {
        final dest = File(
          path.join(
            tempDirectory.path,
            'trailing_${trailingCase.label.replaceAll(' ', '_')}.bin',
          ),
        );
        final transport = ArrRunnerRpcTransport(
          baseUrl: 'http://runner.local:8099',
          token: 'tok',
          serviceName: 'test-runner',
          maxResponseBytes: 1024,
          httpClient: MockClient.streaming((_, _) async {
            return http.StreamedResponse(
              Stream<List<int>>.fromIterable(<List<int>>[
                encodeMediaStreamDataFrame(const <int>[1, 2, 3]),
                encodeMediaStreamEndFrame(3),
                trailingCase.trailing,
              ]),
              200,
              headers: const <String, String>{
                'content-type': 'application/octet-stream',
                mediaStreamFramingHeader: mediaStreamFramingVersion,
              },
            );
          }),
        );
        try {
          await expectLater(
            transport.streamMediaToFile(
              const RunnerFetchMediaRequest(
                url: 'https://cdn.example.com/file.bin',
                allowedHosts: <String>['cdn.example.com'],
                maxBytes: 64,
              ),
              dest,
            ),
            throwsA(
              isA<UpstreamError>().having(
                (error) => error.message,
                'message',
                contains('trailing data after end-of-stream frame'),
              ),
            ),
            reason: trailingCase.label,
          );
          expect(await dest.exists(), isFalse, reason: trailingCase.label);
          expect(
            tempDirectory.listSync().where((e) => e.path.endsWith('.tmp')),
            isEmpty,
            reason: trailingCase.label,
          );
        } finally {
          transport.close();
        }
      }
    });
  });
}

final class _CallbackClient extends http.BaseClient {
  _CallbackClient(this._handler);

  final Future<http.StreamedResponse> Function(http.BaseRequest request)
  _handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _handler(request);
}
