import 'package:path/path.dart' as path;
import 'package:uniseerr_core/uniseerr_core.dart';

/// Semantic classification of a file inside an ASMR/voicework release.
enum ClassifiedFileKind { audio, script, extra, cover, ignored }

/// Classifies archive/directory entries and removes redundant lossy duplicates
/// both pre-download (on [FileTreeDownloadPlan]) and post-extraction.
final class ArchiveClassifier {
  const ArchiveClassifier();

  static const Set<String> losslessExtensions = <String>{'.flac', '.wav'};
  static const Set<String> dedupedLossyExtensions = <String>{
    '.mp3',
    '.aac',
    '.m4a',
  };
  static const Set<String> allAudioExtensions = <String>{
    '.flac',
    '.wav',
    '.mp3',
    '.aac',
    '.m4a',
    '.ogg',
    '.opus',
  };
  static const Set<String> subtitleExtensions = <String>{
    '.lrc',
    '.srt',
    '.ass',
    '.vtt',
  };
  static const Set<String> imageExtensions = <String>{
    '.jpg',
    '.jpeg',
    '.png',
    '.webp',
    '.gif',
    '.bmp',
  };
  static const Set<String> extraDocumentExtensions = <String>{
    '.pdf',
    '.cbz',
    '.epub',
    '.svg',
  };

  static const Set<String> _junkNames = <String>{
    '.ds_store',
    'thumbs.db',
    'desktop.ini',
  };

  static const List<String> _coverStemKeywords = <String>[
    'cover',
    'folder',
    'front',
    'main',
    'jacket',
  ];

  static const List<String> _rejectedScriptKeywords = <String>[
    'readme',
    'license',
    'copying',
    'changelog',
    '注意',
    'はじめにお読み',
    '利用規約',
    'クレジット',
  ];

  static final RegExp _rejectedScriptTokenPattern = RegExp(
    r'(?:^|[^a-z0-9])(?:info|credit|credits)(?:$|[^a-z0-9])',
    caseSensitive: false,
  );

  static const List<String> _scriptKeywords = <String>[
    'script',
    '台本',
    '字幕',
    'subtitle',
    'lyric',
    '歌詞',
    'scenario',
    'シナリオ',
    'lrc',
  ];

  static const List<String> _variantKeywords = <String>[
    'seなし',
    'no se',
    'no_se',
    'no-se',
    'se無し',
    '効果音なし',
    'binaural',
    'dummy head',
    'dummy_head',
    'dummy-head',
    'ku100',
    'bonus',
    'omake',
    'フリートーク',
    'free talk',
    'free_talk',
    'free-talk',
  ];

  static final RegExp _formatOnlyDirectoryPattern = RegExp(
    r'^(?:mp3|aac|m4a|flac|wav|lossy|lossless|high|low|hq|lq|audio)(?:[_\-\s]*(?:\d+kbps|128|192|256|320|16bit|24bit|44\.1|48|96|ver|version))*$',
    caseSensitive: false,
  );
  static final RegExp _lossyFormatDirectoryPattern = RegExp(
    r'^(?:mp3|aac|m4a|lossy)(?:[_\-\s]*(?:\d+kbps|128|192|256|320|ver|version))*$',
    caseSensitive: false,
  );
  static final RegExp _variantFormatPrefix = RegExp(
    r'^(?:mp3|aac|m4a|flac|wav)(?=[(（\[ _-])',
    caseSensitive: false,
  );

  /// Classifies a single relative file path within a release tree.
  static ClassifiedFileKind classifyPath(String relativePath) {
    final normalized = _normalizeRelative(relativePath);
    if (normalized.isEmpty) {
      return ClassifiedFileKind.ignored;
    }
    final segments = normalized.split('/');
    if (segments.any((segment) => segment.toLowerCase() == '__macosx')) {
      return ClassifiedFileKind.ignored;
    }
    final fileName = segments.last;
    final lowerName = fileName.toLowerCase();
    if (_junkNames.contains(lowerName) || lowerName.startsWith('._')) {
      return ClassifiedFileKind.ignored;
    }

    final extension = path.posix.extension(lowerName);
    final stem = path.posix.basenameWithoutExtension(lowerName);
    final directorySegments = segments.length > 1
        ? segments.sublist(0, segments.length - 1)
        : const <String>[];

    if (allAudioExtensions.contains(extension)) {
      return ClassifiedFileKind.audio;
    }

    if (subtitleExtensions.contains(extension)) {
      return ClassifiedFileKind.script;
    }

    if (extension == '.txt' || extension == '.pdf') {
      if (_isRejectedScriptName(stem)) {
        return ClassifiedFileKind.ignored;
      }
      final hasScriptHint =
          _containsAnyKeyword(stem, _scriptKeywords) ||
          directorySegments.any(
            (segment) => _containsAnyKeyword(segment, _scriptKeywords),
          );
      if (hasScriptHint) {
        return ClassifiedFileKind.script;
      }
      if (extension == '.txt' && directorySegments.length <= 1) {
        return ClassifiedFileKind.script;
      }
      if (extension == '.pdf') {
        return ClassifiedFileKind.extra;
      }
      return ClassifiedFileKind.ignored;
    }

    if (imageExtensions.contains(extension)) {
      final isCoverCandidate =
          directorySegments.length <= 1 &&
          _coverStemKeywords.any(
            (keyword) => stem == keyword || stem.startsWith('${keyword}_'),
          );
      if (isCoverCandidate) {
        return ClassifiedFileKind.cover;
      }
      return ClassifiedFileKind.extra;
    }

    if (extraDocumentExtensions.contains(extension)) {
      return ClassifiedFileKind.extra;
    }

    return ClassifiedFileKind.ignored;
  }

  /// Drops redundant `.mp3`/`.aac`/`.m4a` entries when lossless `.flac`/`.wav`
  /// counterparts exist, while preserving distinct variants (for example
  /// `no_se`, `binaural`, `ku100`, `bonus`, `omake`, or `free talk`).
  static List<String> pruneRedundantLossyPaths(Iterable<String> relativePaths) {
    final allPaths = relativePaths.toList(growable: false);
    final losslessKeys = <String>{};
    var hasAnyLossless = false;

    for (final rawPath in allPaths) {
      final normalized = _normalizeRelative(rawPath);
      final extension = path.posix.extension(normalized.toLowerCase());
      if (losslessExtensions.contains(extension)) {
        hasAnyLossless = true;
        losslessKeys.add(_dedupKey(normalized));
      }
    }

    if (!hasAnyLossless) {
      return allPaths;
    }

    final kept = <String>[];
    for (final rawPath in allPaths) {
      final normalized = _normalizeRelative(rawPath);
      final extension = path.posix.extension(normalized.toLowerCase());
      if (!dedupedLossyExtensions.contains(extension)) {
        kept.add(rawPath);
        continue;
      }
      // A bonus or alternate mix can itself have a lossless mirror.
      // Compare the full variant key before preserving unmatched extras.
      if (losslessKeys.contains(_dedupKey(normalized))) {
        continue;
      }
      if (isDistinctVariantPath(normalized)) {
        kept.add(rawPath);
        continue;
      }
      if (_isInsideLossyOnlyDirectory(normalized)) {
        continue;
      }
      kept.add(rawPath);
    }
    return kept;
  }

  /// Applies [pruneRedundantLossyPaths] before download to a
  /// [FileTreeDownloadPlan].
  static FileTreeDownloadPlan pruneRedundantLossyDownloadPlan(
    FileTreeDownloadPlan plan,
  ) {
    final keptSet = pruneRedundantLossyPaths(
      plan.files.map((file) => file.relativePath),
    ).toSet();
    final filteredFiles = plan.files
        .where((file) => keptSet.contains(file.relativePath))
        .toList(growable: false);
    return FileTreeDownloadPlan(files: filteredFiles);
  }

  /// Returns `true` when [relativePath] indicates an intentionally distinct
  /// audio variant that must never be pruned during lossless deduplication.
  static bool isDistinctVariantPath(String relativePath) {
    final lower = _normalizeRelative(relativePath).toLowerCase();
    return _variantKeywords.any(lower.contains);
  }

  static bool _isRejectedScriptName(String lowerStem) {
    return _rejectedScriptKeywords.any(lowerStem.contains) ||
        _rejectedScriptTokenPattern.hasMatch(lowerStem);
  }

  static bool _containsAnyKeyword(String value, List<String> keywords) {
    final lower = value.toLowerCase();
    return keywords.any(lower.contains);
  }

  static bool _isInsideLossyOnlyDirectory(String normalizedPath) {
    final segments = normalizedPath.split('/');
    if (segments.length <= 1) {
      return false;
    }
    for (final segment in segments.sublist(0, segments.length - 1)) {
      if (_lossyFormatDirectoryPattern.hasMatch(segment.trim())) {
        return true;
      }
    }
    return false;
  }

  static String _dedupKey(String normalizedPath) {
    final segments = normalizedPath.split('/');
    final fileName = segments.last;
    final stem = path.posix
        .basenameWithoutExtension(fileName)
        .toLowerCase()
        .trim();
    final directoryParts = <String>[
      for (final segment in segments.sublist(0, segments.length - 1))
        if (!_formatOnlyDirectoryPattern.hasMatch(segment.trim()))
          segment.toLowerCase().trim().replaceFirst(_variantFormatPrefix, ''),
    ];
    return directoryParts.isEmpty ? stem : '${directoryParts.join('/')}/$stem';
  }

  static String _normalizeRelative(String rawPath) {
    return rawPath.replaceAll(r'\', '/').trim();
  }
}
