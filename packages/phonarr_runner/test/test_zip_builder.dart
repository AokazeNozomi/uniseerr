import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';

/// Specification for a single raw ZIP entry in [buildCustomZip].
final class RawZipEntry {
  const RawZipEntry({
    required this.name,
    required this.data,
    this.versionMadeBy = (3 << 8) | 20,
    this.externalFileAttributes = 0x81A4 << 16,
    this.declaredUncompressedSizeOverride,
    this.compress = true,
  });

  final String name;
  final Uint8List data;
  final int versionMadeBy;
  final int externalFileAttributes;
  final int? declaredUncompressedSizeOverride;
  final bool compress;
}

/// Builds a standard `.px` extension archive from text payloads.
Uint8List buildPxZip({
  required Map<String, Object?> manifest,
  required String script,
  String? settingsJson,
  String? filtersJson,
  List<RawZipEntry> extraEntries = const <RawZipEntry>[],
}) {
  final entries = <RawZipEntry>[
    RawZipEntry(
      name: 'Payload/source.json',
      data: Uint8List.fromList(utf8.encode(jsonEncode(manifest))),
    ),
    RawZipEntry(
      name: 'Payload/main.js',
      data: Uint8List.fromList(utf8.encode(script)),
    ),
    if (settingsJson != null)
      RawZipEntry(
        name: 'Payload/settings.json',
        data: Uint8List.fromList(utf8.encode(settingsJson)),
      ),
    if (filtersJson != null)
      RawZipEntry(
        name: 'Payload/filters.json',
        data: Uint8List.fromList(utf8.encode(filtersJson)),
      ),
    ...extraEntries,
  ];
  return buildCustomZip(entries);
}

/// Writes a minimal ZIP archive directly so tests can craft symlinks,
/// duplicate paths, traversal names, and spoofed central-directory sizes.
Uint8List buildCustomZip(List<RawZipEntry> entries) {
  final out = BytesBuilder(copy: false);
  final centralDirectory = BytesBuilder(copy: false);

  for (final entry in entries) {
    final nameBytes = utf8.encode(entry.name);
    final rawData = entry.data;
    final compressedData = entry.compress
        ? Uint8List.fromList(ZLibEncoder().encode(rawData).sublist(2))
        : rawData;
    // Strip zlib header (2 bytes) + Adler32 trailer (4 bytes) when deflating.
    final payload = entry.compress
        ? Uint8List.sublistView(compressedData, 0, compressedData.length - 4)
        : rawData;
    final compressionMethod = entry.compress ? 8 : 0;
    final crc = getCrc32(rawData);
    final localOffset = out.length;
    final declaredUncompressed =
        entry.declaredUncompressedSizeOverride ?? rawData.length;

    // Local file header
    out
      ..add(_uint32Le(0x04034B50))
      ..add(_uint16Le(20)) // version needed
      ..add(_uint16Le(0x0800)) // UTF-8 filename flag
      ..add(_uint16Le(compressionMethod))
      ..add(_uint16Le(0)) // mod time
      ..add(_uint16Le(0)) // mod date
      ..add(_uint32Le(crc))
      ..add(_uint32Le(payload.length))
      ..add(_uint32Le(rawData.length))
      ..add(_uint16Le(nameBytes.length))
      ..add(_uint16Le(0)) // extra length
      ..add(nameBytes)
      ..add(payload);

    // Central directory header
    centralDirectory
      ..add(_uint32Le(0x02014B50))
      ..add(_uint16Le(entry.versionMadeBy))
      ..add(_uint16Le(20)) // version needed
      ..add(_uint16Le(0x0800)) // UTF-8 filename flag
      ..add(_uint16Le(compressionMethod))
      ..add(_uint16Le(0)) // mod time
      ..add(_uint16Le(0)) // mod date
      ..add(_uint32Le(crc))
      ..add(_uint32Le(payload.length))
      ..add(_uint32Le(declaredUncompressed))
      ..add(_uint16Le(nameBytes.length))
      ..add(_uint16Le(0)) // extra length
      ..add(_uint16Le(0)) // comment length
      ..add(_uint16Le(0)) // disk start
      ..add(_uint16Le(0)) // internal attrs
      ..add(_uint32Le(entry.externalFileAttributes))
      ..add(_uint32Le(localOffset))
      ..add(nameBytes);
  }

  final centralDirectoryBytes = centralDirectory.takeBytes();
  final centralDirectoryOffset = out.length;
  out.add(centralDirectoryBytes);

  // End of central directory
  out
    ..add(_uint32Le(0x06054B50))
    ..add(_uint16Le(0)) // disk number
    ..add(_uint16Le(0)) // cd disk
    ..add(_uint16Le(entries.length))
    ..add(_uint16Le(entries.length))
    ..add(_uint32Le(centralDirectoryBytes.length))
    ..add(_uint32Le(centralDirectoryOffset))
    ..add(_uint16Le(0)); // comment length

  return out.takeBytes();
}

Uint8List _uint16Le(int value) =>
    Uint8List.fromList(<int>[value & 0xFF, (value >> 8) & 0xFF]);

Uint8List _uint32Le(int value) => Uint8List.fromList(<int>[
  value & 0xFF,
  (value >> 8) & 0xFF,
  (value >> 16) & 0xFF,
  (value >> 24) & 0xFF,
]);

Map<String, Object?> sampleManifest({
  String id = 'example.audio',
  String baseUrl = 'https://audio.example.com',
  List<String> allowedHosts = const <String>[
    'audio.example.com',
    '*.cdn.example.com',
  ],
  String jpProxyPolicy = 'never',
}) => <String, Object?>{
  'id': id,
  'name': 'Example Audio',
  'version': '1.0.0',
  'baseUrl': baseUrl,
  'allowedHosts': allowedHosts,
  'jpProxyPolicy': jpProxyPolicy,
  'contentRating': 'safe',
  'languages': const <String>['ja', 'en'],
  'capabilities': const <String>['browse', 'search', 'detail', 'download'],
};
