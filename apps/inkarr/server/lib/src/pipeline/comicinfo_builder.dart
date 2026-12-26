import 'package:meta/meta.dart';
import 'package:xml/xml.dart';

export 'cbz_archive.dart';

/// Maximum entry count allowed during CBZ preflight inspection.
const int defaultMaxCbzFiles = 5000;

/// Maximum cumulative uncompressed byte quota allowed during CBZ preflight
/// inspection (`8 GiB`).
const int defaultMaxCbzUncompressedBytes = 8 * 1024 * 1024 * 1024;

/// Maximum size accepted when reading an embedded `ComicInfo.xml` (`2 MiB`).
const int maxComicInfoBytes = 2 * 1024 * 1024;

const String comicInfoEntryName = 'ComicInfo.xml';

/// Immutable metadata model serialized to ComicRack `ComicInfo.xml`.
@immutable
final class ComicInfoMetadata {
  const ComicInfoMetadata({
    required this.title,
    this.series,
    this.summary,
    this.writers = const <String>[],
    this.pencillers = const <String>[],
    this.tags = const <String>[],
    this.languageIso,
    this.pageCount,
    this.web,
    this.isManga = true,
    this.isAdult = false,
    this.number,
    this.volume,
    this.year,
    this.canonicalIds = const <String, String>{},
    this.notes,
  });

  final String title;
  final String? series;
  final String? summary;
  final List<String> writers;
  final List<String> pencillers;
  final List<String> tags;
  final String? languageIso;
  final int? pageCount;
  final String? web;
  final bool isManga;
  final bool isAdult;
  final String? number;
  final int? volume;
  final int? year;
  final Map<String, String> canonicalIds;
  final String? notes;
}

/// Pure XML builder and parser for `ComicInfo.xml` using `package:xml`.
final class ComicInfoBuilder {
  const ComicInfoBuilder._();

  /// Builds a formatted UTF-8 XML document string with proper XML escaping and
  /// control-character stripping.
  static String buildXml(ComicInfoMetadata metadata) {
    final builder = XmlNodeBuilder();
    builder
      ..processing('xml', 'version="1.0" encoding="utf-8"')
      ..element(
        'ComicInfo',
        nest: () {
          void writeElement(String tag, String? rawValue) {
            final sanitized = _stripInvalidXmlChars(rawValue)?.trim();
            if (sanitized != null && sanitized.isNotEmpty) {
              builder.element(tag, nest: sanitized);
            }
          }

          writeElement('Title', metadata.title);
          writeElement('Series', metadata.series ?? metadata.title);
          writeElement('Number', metadata.number);
          if (metadata.volume != null) {
            writeElement('Volume', '${metadata.volume}');
          }
          writeElement('Summary', metadata.summary);
          if (metadata.year != null) {
            writeElement('Year', '${metadata.year}');
          }
          writeElement('Writer', _joinNonEmpty(metadata.writers));
          writeElement('Penciller', _joinNonEmpty(metadata.pencillers));
          writeElement('Tags', _joinNonEmpty(metadata.tags));
          writeElement('LanguageISO', metadata.languageIso);
          if (metadata.pageCount != null && metadata.pageCount! >= 0) {
            writeElement('PageCount', '${metadata.pageCount}');
          }
          writeElement('Web', metadata.web);
          builder.element('Manga', nest: metadata.isManga ? 'Yes' : 'No');
          if (metadata.isAdult) {
            builder.element('AgeRating', nest: 'Adults Only 18+');
          }
          final formattedNotes = _formatNotes(
            canonicalIds: metadata.canonicalIds,
            explicitNotes: metadata.notes,
          );
          writeElement('Notes', formattedNotes);
        },
      );
    return builder.buildDocument().toXmlString(
      pretty: true,
      preserveWhitespace: (XmlNode node) =>
          node is XmlElement &&
          (node.name.local == 'Summary' || node.name.local == 'Notes'),
    );
  }

  /// Parses an existing `ComicInfo.xml` document into [ComicInfoMetadata].
  static ComicInfoMetadata? parseXml(String xmlContent) {
    final XmlDocument document;
    try {
      document = XmlDocument.parse(xmlContent);
    } on XmlException {
      return null;
    }
    final root = document.rootElement;
    if (root.name.local != 'ComicInfo') {
      return null;
    }
    String? readText(String tag) {
      final element = root.getElement(tag);
      final text = element?.innerText.trim();
      return (text == null || text.isEmpty) ? null : text;
    }

    List<String> readCsv(String tag) {
      final raw = readText(tag);
      if (raw == null) {
        return const <String>[];
      }
      return raw
          .split(',')
          .map((item) => item.trim())
          .where((item) => item.isNotEmpty)
          .toList(growable: false);
    }

    final title = readText('Title') ?? readText('Series');
    if (title == null) {
      return null;
    }
    final ageRating = readText('AgeRating')?.toLowerCase() ?? '';
    final isAdult =
        ageRating.contains('18+') ||
        ageRating.contains('adults only') ||
        ageRating == 'x';
    final mangaFlag = readText('Manga')?.toLowerCase();
    final notes = readText('Notes');
    final canonicalIds = parseCanonicalIdsFromNotes(notes);

    return ComicInfoMetadata(
      title: title,
      series: readText('Series'),
      summary: readText('Summary'),
      writers: readCsv('Writer'),
      pencillers: readCsv('Penciller'),
      tags: readCsv('Tags'),
      languageIso: readText('LanguageISO'),
      pageCount: int.tryParse(readText('PageCount') ?? ''),
      web: readText('Web'),
      isManga: mangaFlag != 'no',
      isAdult: isAdult,
      number: readText('Number'),
      volume: int.tryParse(readText('Volume') ?? ''),
      year: int.tryParse(readText('Year') ?? ''),
      canonicalIds: canonicalIds,
      notes: notes,
    );
  }

  static const Set<String> _knownCanonicalIdKeys = <String>{
    'anilist',
    'mal',
    'myanimelist',
    'mangadex',
    'mu',
    'mangaupdates',
    'dlsite',
    'tmdb',
    'tvdb',
    'imdb',
    'anidb',
    'kitsu',
    'inkarr',
    'phonarr',
  };

  /// Extracts known canonical identifier pairs such as `AniList:12345` or
  /// `dlsite:RJ123456` from a `ComicInfo.xml` `Notes` field.
  static Map<String, String> parseCanonicalIdsFromNotes(String? notes) {
    if (notes == null || notes.trim().isEmpty) {
      return const <String, String>{};
    }
    final result = <String, String>{};
    final pattern = RegExp(
      r'(?:^|[\s;,])([A-Za-z][A-Za-z0-9._-]{1,39}):([A-Za-z0-9._-]+)',
    );
    for (final match in pattern.allMatches(notes)) {
      final rawKey = match.group(1)!.toLowerCase();
      final value = match.group(2)!;
      if (!_knownCanonicalIdKeys.contains(rawKey)) {
        continue;
      }
      result[rawKey] = value;
    }
    return result;
  }

  static String? _formatNotes({
    required Map<String, String> canonicalIds,
    String? explicitNotes,
  }) {
    final parts = <String>[];
    final sortedKeys = canonicalIds.keys.toList()..sort();
    for (final key in sortedKeys) {
      final value = canonicalIds[key]?.trim();
      if (value == null || value.isEmpty) {
        continue;
      }
      final label = _displayProviderLabel(key);
      parts.add('$label:$value');
    }
    final cleanedExplicit = _stripInvalidXmlChars(explicitNotes)?.trim();
    if (cleanedExplicit != null && cleanedExplicit.isNotEmpty) {
      parts.add(cleanedExplicit);
    }
    if (parts.isEmpty) {
      return null;
    }
    return parts.join('; ');
  }

  static String _displayProviderLabel(String providerKey) =>
      switch (providerKey.trim().toLowerCase()) {
        'anilist' => 'AniList',
        'mal' || 'myanimelist' => 'MAL',
        'mangadex' => 'MangaDex',
        'mu' || 'mangaupdates' => 'MangaUpdates',
        _ => providerKey.trim(),
      };

  static String? _joinNonEmpty(List<String> values) {
    final cleaned = values
        .map((item) => _stripInvalidXmlChars(item)?.trim() ?? '')
        .where((item) => item.isNotEmpty)
        .toList(growable: false);
    if (cleaned.isEmpty) {
      return null;
    }
    return cleaned.join(', ');
  }

  static String? _stripInvalidXmlChars(String? raw) {
    if (raw == null) {
      return null;
    }
    final buffer = StringBuffer();
    for (final rune in raw.runes) {
      final allowed =
          rune == 0x09 ||
          rune == 0x0A ||
          rune == 0x0D ||
          (rune >= 0x20 && rune <= 0xD7FF) ||
          (rune >= 0xE000 && rune <= 0xFFFD) ||
          (rune >= 0x10000 && rune <= 0x10FFFF);
      if (allowed) {
        buffer.writeCharCode(rune);
      }
    }
    return buffer.toString();
  }
}
