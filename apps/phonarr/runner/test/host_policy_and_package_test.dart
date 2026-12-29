import 'dart:convert';
import 'dart:typed_data';

import 'package:phonarr_runner/phonarr_runner.dart';
import 'package:test/test.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'test_zip_builder.dart';

void main() {
  group('isHostAllowedByPatterns and normalizeAllowedHosts', () {
    test('normalizes exact hosts and subdomain wildcards', () {
      final normalized = normalizeAllowedHosts(<String>[
        ' Audio.Example.COM. ',
        '*.CDN.example.com',
        'audio.example.com',
      ]);
      expect(
        normalized,
        equals(<String>['audio.example.com', '*.cdn.example.com']),
      );
      expect(isHostAllowedByPatterns('audio.example.com', normalized), isTrue);
      expect(
        isHostAllowedByPatterns('edge1.cdn.example.com', normalized),
        isTrue,
      );
      expect(
        isHostAllowedByPatterns('a.b.cdn.example.com', normalized),
        isTrue,
      );
      expect(isHostAllowedByPatterns('cdn.example.com', normalized), isFalse);
      expect(
        isHostAllowedByPatterns('notcdn.example.com', normalized),
        isFalse,
      );
      expect(
        isHostAllowedByPatterns('evil-audio.example.com', normalized),
        isFalse,
      );
      expect(
        isHostAllowedByPatterns('audio.example.com.evil.test', normalized),
        isFalse,
      );
    });

    test('rejects empty list, bare wildcard, and malformed patterns', () {
      expect(
        () => normalizeAllowedHosts(const <String>[]),
        throwsA(isA<ValidationError>()),
      );
      for (final bad in const <String>[
        '*',
        '*.',
        'foo.*.example.com',
        '*example.com',
        'https://example.com',
        'example.com:443',
        '.example.com',
        'example..com',
        '',
        '   ',
        '*.93.184.216.34',
        'localhost',
        'sub.localhost',
        'printer.local',
        'service.internal',
        'router.home.arpa',
        'intranet',
        'gluetun',
        '*.local',
        '*.internal',
        '*.home.arpa',
        '*.app.internal',
        '127.0.0.1',
        '169.254.169.254',
        '10.0.0.1',
        '172.16.0.1',
        '192.168.1.1',
        '100.64.0.1',
        '0.0.0.0',
        '::1',
        'fc00::1',
        'fe80::1',
      ]) {
        expect(
          () => normalizeAllowedHosts(<String>[bad]),
          throwsA(isA<ValidationError>()),
          reason: 'Expected "$bad" to be rejected',
        );
      }
      expect(
        normalizeAllowedHosts(const <String>['93.184.216.34']),
        equals(const <String>['93.184.216.34']),
      );
    });

    test('validateAllowedPublicHttpUrl rejects single-label and reserved internal domains', () {
      for (final host in const <String>[
        'localhost',
        'app.localhost',
        'printer.local',
        'service.internal',
        'router.home.arpa',
        'gluetun',
      ]) {
        expect(
          () => validateAllowedPublicHttpUrl(
            'http://$host/secret',
            allowedHosts: <String>[host],
          ),
          throwsA(isA<ForbiddenError>()),
          reason: 'Expected "$host" to be blocked',
        );
      }
    });

    test('never matches IP literals against wildcards', () {
      expect(
        isHostAllowedByPatterns('93.184.216.34', const <String>['*']),
        isFalse,
      );
      expect(
        isHostAllowedByPatterns('93.184.216.34', const <String>['*.216.34']),
        isFalse,
      );
      expect(
        isHostAllowedByPatterns('93.184.216.34', const <String>[
          '93.184.216.34',
        ]),
        isTrue,
      );
    });
  });

  group('PxPackageLoader', () {
    const loader = PxPackageLoader();

    test('loads valid .px package with optional settings and filters', () {
      final zipBytes = buildPxZip(
        manifest: sampleManifest(jpProxyPolicy: 'fallback_403_451'),
        script: 'function search(q, page, filters) { return { items: [], hasMore: false }; }',
        settingsJson: '{"fields":[{"key":"region","type":"text"}]}',
        filtersJson: '[{"id":"lang","values":["ja","en"]}]',
      );

      final package = loader.loadBytes(zipBytes);
      expect(package.manifest.id, equals('example.audio'));
      expect(
        package.manifest.jpProxyPolicy,
        equals(JpProxyPolicy.fallback403451),
      );
      expect(
        package.manifest.allowedHosts,
        equals(<String>['audio.example.com', '*.cdn.example.com']),
      );
      expect(package.script, contains('function search'));
      expect(package.settingsSchemaJson, isNotNull);
      expect(package.filtersJson, isNotNull);
    });

    test('rejects missing required Payload entries', () {
      final missingManifest = buildCustomZip(<RawZipEntry>[
        RawZipEntry(
          name: 'Payload/main.js',
          data: Uint8List.fromList(utf8.encode('function browse() {}')),
        ),
      ]);
      expect(
        () => loader.loadBytes(missingManifest),
        throwsA(isA<ValidationError>()),
      );

      final missingScript = buildCustomZip(<RawZipEntry>[
        RawZipEntry(
          name: 'Payload/source.json',
          data: Uint8List.fromList(utf8.encode(jsonEncode(sampleManifest()))),
        ),
      ]);
      expect(
        () => loader.loadBytes(missingScript),
        throwsA(isA<ValidationError>()),
      );

      final emptyScript = buildPxZip(manifest: sampleManifest(), script: '   ');
      expect(
        () => loader.loadBytes(emptyScript),
        throwsA(isA<ValidationError>()),
      );
    });

    test('rejects path traversal, leading slash, and backslashes', () {
      for (final badPath in const <String>[
        '../escape.js',
        'Payload/../escape.js',
        '/etc/passwd',
        r'Payload\evil.js',
      ]) {
        final zipBytes = buildPxZip(
          manifest: sampleManifest(),
          script: 'function browse() {}',
          extraEntries: <RawZipEntry>[
            RawZipEntry(
              name: badPath,
              data: Uint8List.fromList(utf8.encode('bad')),
            ),
          ],
        );
        expect(
          () => loader.loadBytes(zipBytes),
          throwsA(isA<ForbiddenError>()),
          reason: 'Expected "$badPath" to be rejected',
        );
      }
    });

    test('rejects symlink and non-regular FIFO entries in central directory for Unix and Darwin', () {
      for (final osId in const <int>[3, 19]) {
        final symlinkZip = buildPxZip(
          manifest: sampleManifest(),
          script: 'function browse() {}',
          extraEntries: <RawZipEntry>[
            RawZipEntry(
              name: 'Payload/link',
              data: Uint8List.fromList(utf8.encode('/etc/passwd')),
              versionMadeBy: (osId << 8) | 20,
              externalFileAttributes: 0xA1FF << 16,
            ),
          ],
        );
        expect(
          () => loader.loadBytes(symlinkZip),
          throwsA(isA<ForbiddenError>()),
          reason: 'Expected symlink with OS id $osId to be rejected',
        );

        final fifoZip = buildPxZip(
          manifest: sampleManifest(),
          script: 'function browse() {}',
          extraEntries: <RawZipEntry>[
            RawZipEntry(
              name: 'Payload/pipe',
              data: Uint8List(0),
              versionMadeBy: (osId << 8) | 20,
              externalFileAttributes: 0x1180 << 16,
            ),
          ],
        );
        expect(
          () => loader.loadBytes(fifoZip),
          throwsA(isA<ForbiddenError>()),
          reason: 'Expected FIFO with OS id $osId to be rejected',
        );
      }
    });

    test('rejects duplicate entry paths (exact and case-insensitive)', () {
      final duplicateZip = buildPxZip(
        manifest: sampleManifest(),
        script: 'function browse() {}',
        extraEntries: <RawZipEntry>[
          RawZipEntry(
            name: 'payload/MAIN.js',
            data: Uint8List.fromList(utf8.encode('function browse() {}')),
          ),
        ],
      );
      expect(
        () => loader.loadBytes(duplicateZip),
        throwsA(isA<ValidationError>()),
      );
    });

    test('rejects encrypted entries in .px archive', () {
      final zipBytes = buildPxZip(
        manifest: sampleManifest(),
        script: 'function browse() {}',
      );
      final patched = Uint8List.fromList(zipBytes);
      final data = ByteData.sublistView(patched);
      var offset = 0;
      var patchedEntry = false;
      while (offset + 46 <= patched.length) {
        if (data.getUint32(offset, Endian.little) == 0x02014B50) {
          final flags = data.getUint16(offset + 8, Endian.little);
          data.setUint16(offset + 8, flags | 0x1, Endian.little);
          patchedEntry = true;
          break;
        }
        offset += 1;
      }
      expect(patchedEntry, isTrue);
      expect(() => loader.loadBytes(patched), throwsA(isA<ForbiddenError>()));
    });

    test('rejects archives exceeding max entry count', () {
      final extras = List<RawZipEntry>.generate(
        63,
        (index) => RawZipEntry(
          name: 'Payload/extra_$index.txt',
          data: Uint8List.fromList(<int>[index]),
        ),
      );
      final zipBytes = buildPxZip(
        manifest: sampleManifest(),
        script: 'function browse() {}',
        extraEntries: extras,
      );
      expect(() => loader.loadBytes(zipBytes), throwsA(isA<ValidationError>()));
    });

    test('rejects declared oversize and spoofed decompression bomb', () {
      final declaredOversize = buildPxZip(
        manifest: sampleManifest(),
        script: 'function browse() {}',
        extraEntries: <RawZipEntry>[
          RawZipEntry(
            name: 'Payload/big.bin',
            data: Uint8List(16),
            declaredUncompressedSizeOverride: 11 * 1024 * 1024,
          ),
        ],
      );
      expect(
        () => loader.loadBytes(declaredOversize),
        throwsA(isA<ValidationError>()),
      );

      final smallLoader = const PxPackageLoader(maxUncompressedBytes: 2048);
      final spoofedBomb = buildPxZip(
        manifest: sampleManifest(),
        script: 'function browse() {}',
        extraEntries: <RawZipEntry>[
          RawZipEntry(
            name: 'Payload/bomb.txt',
            data: Uint8List.fromList(List<int>.filled(4096, 0x41)),
            declaredUncompressedSizeOverride: 32,
          ),
        ],
      );
      expect(
        () => smallLoader.loadBytes(spoofedBomb),
        throwsA(isA<ValidationError>()),
      );
    });

    test(
      'rejects manifest with empty allowedHosts, wildcard, or off-host baseUrl',
      () {
        final emptyHosts = buildPxZip(
          manifest: sampleManifest(allowedHosts: const <String>[]),
          script: 'function browse() {}',
        );
        expect(
          () => loader.loadBytes(emptyHosts),
          throwsA(isA<ValidationError>()),
        );

        final wildcardHost = buildPxZip(
          manifest: sampleManifest(allowedHosts: const <String>['*']),
          script: 'function browse() {}',
        );
        expect(
          () => loader.loadBytes(wildcardHost),
          throwsA(isA<ValidationError>()),
        );

        final offHostBase = buildPxZip(
          manifest: sampleManifest(
            baseUrl: 'https://other.example.org',
            allowedHosts: const <String>['audio.example.com'],
          ),
          script: 'function browse() {}',
        );
        expect(
          () => loader.loadBytes(offHostBase),
          throwsA(isA<ForbiddenError>()),
        );
      },
    );
  });
}
