import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:phonarr/phonarr.dart';
import 'package:test/test.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'test_support.dart';

final List<int> _pngBytes = <int>[
  0x89,
  0x50,
  0x4E,
  0x47,
  0x0D,
  0x0A,
  0x1A,
  0x0A,
  0x00,
];

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await createPackageTestTempDir('phonarr_pipeline_test_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('ArchiveClassifier', () {
    test('matches format mirrors within each distinct variant', () {
      const paths = [
        'bonus/intro.mp3',
        'bonus/intro.wav',
        'wav/01.wav',
        'mp3(no_se)/01.mp3',
        'wav(no_se)/01.wav',
        'mp3(no_se)/02.mp3',
        'mp3(binaural)/01.mp3',
      ];
      expect(ArchiveClassifier.pruneRedundantLossyPaths(paths), [
        'bonus/intro.wav',
        'wav/01.wav',
        'wav(no_se)/01.wav',
        'mp3(no_se)/02.mp3',
        'mp3(binaural)/01.mp3',
      ]);
    });

    test(
      'prunes redundant lossy tracks while preserving distinct variants',
      () {
        const paths = <String>[
          'wav/01_opening.wav',
          'mp3/01_opening.mp3',
          'mp3/02_mirror.mp3',
          'flac/03_whisper.flac',
          '03_whisper.m4a',
          'mp3_no_se/01_opening.mp3',
          '04_track_SEなし.mp3',
          '05_ku100_binaural.mp3',
          '06_bonus_omake.aac',
          'mp3/07_フリートーク.mp3',
          '08_free talk.m4a',
          '09_効果音なし.mp3',
          '10_dummy head.mp3',
        ];
        final kept = ArchiveClassifier.pruneRedundantLossyPaths(paths);
        expect(kept, contains('wav/01_opening.wav'));
        expect(kept, contains('flac/03_whisper.flac'));
        expect(kept, isNot(contains('mp3/01_opening.mp3')));
        expect(kept, isNot(contains('mp3/02_mirror.mp3')));
        expect(kept, isNot(contains('03_whisper.m4a')));
        expect(kept, contains('mp3_no_se/01_opening.mp3'));
        expect(kept, contains('04_track_SEなし.mp3'));
        expect(kept, contains('05_ku100_binaural.mp3'));
        expect(kept, contains('06_bonus_omake.aac'));
        expect(kept, contains('mp3/07_フリートーク.mp3'));
        expect(kept, contains('08_free talk.m4a'));
        expect(kept, contains('09_効果音なし.mp3'));
        expect(kept, contains('10_dummy head.mp3'));
      },
    );

    test('prunes FileTreeDownloadPlan pre-download', () {
      const plan = FileTreeDownloadPlan(
        files: <DownloadTreeFile>[
          DownloadTreeFile(
            relativePath: 'flac/01_track.flac',
            url: 'https://cdn.example.com/01.flac',
          ),
          DownloadTreeFile(
            relativePath: 'mp3/01_track.mp3',
            url: 'https://cdn.example.com/01.mp3',
          ),
          DownloadTreeFile(
            relativePath: 'mp3_no_se/01_track.mp3',
            url: 'https://cdn.example.com/01_nose.mp3',
          ),
        ],
      );
      final pruned = ArchiveClassifier.pruneRedundantLossyDownloadPlan(plan);
      expect(pruned.files.map((file) => file.relativePath).toList(), <String>[
        'flac/01_track.flac',
        'mp3_no_se/01_track.mp3',
      ]);
    });

    test('applies true-script filter and rejects boilerplate names', () {
      expect(
        ArchiveClassifier.classifyPath('scripts/01_track.txt'),
        ClassifiedFileKind.script,
      );
      expect(
        ArchiveClassifier.classifyPath('台本/scene1.pdf'),
        ClassifiedFileKind.script,
      );
      expect(
        ArchiveClassifier.classifyPath('01_track.lrc'),
        ClassifiedFileKind.script,
      );
      expect(
        ArchiveClassifier.classifyPath('01_track.srt'),
        ClassifiedFileKind.script,
      );
      expect(
        ArchiveClassifier.classifyPath('01_track.ass'),
        ClassifiedFileKind.script,
      );
      expect(
        ArchiveClassifier.classifyPath('01_track.vtt'),
        ClassifiedFileKind.script,
      );
      expect(
        ArchiveClassifier.classifyPath('story.txt'),
        ClassifiedFileKind.script,
      );

      for (final rejected in const <String>[
        'readme.txt',
        'LICENSE.txt',
        'COPYING.txt',
        'credit.txt',
        'CHANGELOG.txt',
        'info.txt',
        '注意事項.txt',
        'はじめにお読みください.txt',
        '利用規約.pdf',
        'クレジット.txt',
      ]) {
        expect(
          ArchiveClassifier.classifyPath(rejected),
          ClassifiedFileKind.ignored,
          reason: '$rejected should be rejected from scripts',
        );
      }

      expect(
        ArchiveClassifier.classifyPath('cover.jpg'),
        ClassifiedFileKind.cover,
      );
      expect(
        ArchiveClassifier.classifyPath('bonus/art01.png'),
        ClassifiedFileKind.extra,
      );
      expect(
        ArchiveClassifier.classifyPath('booklet.pdf'),
        ClassifiedFileKind.extra,
      );
    });
  });

  group('AudioProcessor', () {
    test('invokes expected ffmpeg and metaflac arguments atomically', () async {
      final calls = <(String, List<String>)>[];
      final processor = AudioProcessor(
        commandRunner: (executable, arguments) async {
          calls.add((executable, List<String>.from(arguments)));
          final outputPath = arguments.last;
          if (executable == 'ffmpeg') {
            await File(outputPath).writeAsBytes(<int>[1, 2, 3]);
          }
          return ProcessResult(0, 0, '', '');
        },
      );

      final wavFile = File(path.join(tempDir.path, '01.wav'));
      final flacFile = File(path.join(tempDir.path, '01.flac'));
      await wavFile.writeAsBytes(<int>[0, 1, 2]);
      await processor.transcodeWavToFlac(wavFile, flacFile);
      expect(await flacFile.exists(), isTrue);
      expect(calls.first.$1, 'ffmpeg');
      expect(
        calls.first.$2,
        containsAllInOrder(<String>[
          '-protocol_whitelist',
          'file',
          '-f',
          'wav',
          '-i',
          'file:${wavFile.absolute.path}',
          '-c:a',
          'flac',
          '-compression_level',
          '8',
        ]),
      );

      await processor.tagAudioFile(
        flacFile,
        const AudioTrackMetadata(
          title: 'Whi\rsper\n\x00',
          artist: 'VA Name',
          album: 'Album Name',
          albumArtist: 'Circle',
          trackNumber: 1,
        ),
      );
      expect(calls[1].$1, 'metaflac');
      final taggedArg = calls[1].$2.last;
      expect(taggedArg, matches(RegExp(r'\.01\.[0-9a-f]+\.tmp\.flac$')));
      expect(
        calls[1].$2,
        containsAll(<String>[
          '--remove-all-tags',
          '--set-tag=TITLE=Whisper',
          '--set-tag=ARTIST=VA Name',
          '--set-tag=ALBUM=Album Name',
          '--set-tag=ALBUMARTIST=Circle',
          '--set-tag=TRACKNUMBER=1',
          '--',
          taggedArg,
        ]),
      );
      expect(calls[1].$2.sublist(calls[1].$2.length - 2), <String>[
        '--',
        taggedArg,
      ]);
      expect(await flacFile.exists(), isTrue);

      final mp3File = File(path.join(tempDir.path, '02.mp3'));
      await mp3File.writeAsBytes(<int>[3, 4]);
      await processor.tagAudioFile(
        mp3File,
        const AudioTrackMetadata(title: 'Track\r\n2', trackNumber: 2),
      );
      expect(calls[2].$1, 'ffmpeg');
      expect(
        calls[2].$2,
        containsAllInOrder(<String>[
          '-protocol_whitelist',
          'file',
          '-i',
          'file:${mp3File.absolute.path}',
          '-id3v2_version',
          '3',
          '-metadata',
          'title=Track2',
        ]),
      );

      final m4aFile = File(path.join(tempDir.path, '03.m4a'));
      await m4aFile.writeAsBytes(<int>[5, 6]);
      await processor.tagAudioFile(
        m4aFile,
        const AudioTrackMetadata(title: 'Track 3'),
      );
      expect(calls[3].$1, 'ffmpeg');
      expect(
        calls[3].$2,
        containsAllInOrder(<String>[
          '-protocol_whitelist',
          'file',
          '-i',
          'file:${m4aFile.absolute.path}',
          '-map',
          '0',
          '-c',
          'copy',
        ]),
      );

      final coverSource = File(path.join(tempDir.path, 'cover.png'));
      final folderJpg = File(path.join(tempDir.path, 'folder.jpg'));
      await coverSource.writeAsBytes(_pngBytes);
      await processor.sanitizeCoverToJpeg(coverSource, folderJpg);
      expect(await folderJpg.exists(), isTrue);
      expect(
        calls[4].$2,
        containsAllInOrder(<String>[
          '-protocol_whitelist',
          'file',
          '-i',
          'file:${coverSource.absolute.path}',
          '-frames:v',
          '1',
          '-pix_fmt',
          'yuvj420p',
          '-f',
          'mjpeg',
        ]),
      );

      // Non-raster cover must fail before invoking ffmpeg.
      final badCover = File(path.join(tempDir.path, 'evil.svg'));
      await badCover.writeAsString('<svg></svg>');
      final callsBeforeBadCover = calls.length;
      await expectLater(
        processor.sanitizeCoverToJpeg(badCover, folderJpg),
        throwsA(isA<UnsupportedMediaTypeError>()),
      );
      expect(calls.length, callsBeforeBadCover);

      final oversizedCover = File(path.join(tempDir.path, 'huge.png'));
      final tinyProcessor = AudioProcessor(
        maxCoverInputBytes: 4,
        commandRunner: (_, _) async => ProcessResult(0, 0, '', ''),
      );
      await oversizedCover.writeAsBytes(_pngBytes);
      await expectLater(
        tinyProcessor.sanitizeCoverToJpeg(oversizedCover, folderJpg),
        throwsA(isA<ValidationError>()),
      );
    });

    test('enforces subprocess timeout in default runner', () async {
      final scriptFile = File(
        path.join(tempDir.path, Platform.isWindows ? 'slow.cmd' : 'slow.sh'),
      );
      if (Platform.isWindows) {
        await scriptFile.writeAsString(
          '@echo off\r\nping -n 11 127.0.0.1 >nul\r\n',
        );
      } else {
        await scriptFile.writeAsString('#!/bin/sh\nsleep 10\n');
        await Process.run('chmod', <String>['+x', scriptFile.path]);
      }
      final timeoutProcessor = AudioProcessor(
        metaflacExecutable: scriptFile.path,
        metadataTimeout: const Duration(milliseconds: 250),
      );
      final target = File(path.join(tempDir.path, 'slow.flac'));
      await target.writeAsBytes(<int>[1, 2, 3]);
      await expectLater(
        timeoutProcessor.tagAudioFile(
          target,
          const AudioTrackMetadata(title: 'Timeout Test'),
        ),
        throwsA(
          isA<UpstreamError>().having(
            (error) => error.message,
            'message',
            contains('timed out'),
          ),
        ),
      );
    });
  });
}
