import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:inkarr/inkarr.dart';
import 'package:path/path.dart' as path;

final Uint8List jpegBytes = Uint8List.fromList(<int>[
  0xFF,
  0xD8,
  0xFF,
  0xE0,
  0x00,
  0x10,
  0x4A,
  0x46,
  0x49,
  0x46,
  0x00,
  0x01,
]);

final Uint8List pngBytes = Uint8List.fromList(<int>[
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
]);

Uint8List patchZipCentralDirectoryEntry(
  Uint8List zipBytes, {
  required String entryName,
  required int versionMadeBy,
  required int externalFileAttributes,
}) {
  final patched = Uint8List.fromList(zipBytes);
  final data = ByteData.sublistView(patched);
  var offset = 0;
  while (offset + 46 <= patched.length) {
    if (data.getUint32(offset, Endian.little) == 0x02014B50) {
      final nameLength = data.getUint16(offset + 28, Endian.little);
      final extraLength = data.getUint16(offset + 30, Endian.little);
      final commentLength = data.getUint16(offset + 32, Endian.little);
      final nameStart = offset + 46;
      final nameEnd = nameStart + nameLength;
      if (nameEnd <= patched.length) {
        final name = utf8.decode(patched.sublist(nameStart, nameEnd));
        if (name == entryName) {
          data
            ..setUint16(offset + 4, versionMadeBy, Endian.little)
            ..setUint32(offset + 38, externalFileAttributes, Endian.little);
          return patched;
        }
      }
      offset = nameEnd + extraLength + commentLength;
      continue;
    }
    offset += 1;
  }
  throw StateError('Entry "$entryName" not found in ZIP central directory.');
}

LibraryService buildTestLibraryService({
  required InkarrDatabase database,
  required Directory dataDirectory,
  KomgaNotifier? komgaNotifier,
}) {
  final mangaDirectory = Directory(
    path.join(dataDirectory.path, 'media', 'manga'),
  );
  final doujinshiDirectory = Directory(
    path.join(dataDirectory.path, 'doujinshi'),
  );
  return LibraryService(
    database: database,
    cbzPackager: CbzPackager(
      mangaDirectory: mangaDirectory,
      doujinshiDirectory: doujinshiDirectory,
    ),
    libraryScanner: LibraryScanner(
      mangaDirectory: mangaDirectory,
      doujinshiDirectory: doujinshiDirectory,
    ),
    komgaNotifier: komgaNotifier ?? KomgaNotifier(baseUrl: null, apiKey: null),
  );
}
