import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../clients/runner_rpc_client.dart';
import '../domain/inkarr_models.dart';
import '../pipeline/cbz_packager.dart';
import 'extension_service.dart';
import 'library_service.dart';

/// Executes manga/comic fulfillment against an approved user extension inside
/// `inkarr-runner`, enforcing page quotas, magic-byte checks, unique chapter
/// labels, and atomic CBZ promotion.
final class ExtensionFulfillmentRunner {
  const ExtensionFulfillmentRunner({
    required this.extensionService,
    required this.runnerClient,
    required this.libraryService,
    required this.downloadGate,
    required this.packageGate,
    required this.maxPageBytes,
    required this.maxPlanEntries,
    required this.maxTotalDownloadBytes,
    required this.isRequestInactive,
    required this.updateAndNotify,
    required this.maybeAutoHydrateAniList,
    this.maybeSubmitKeigoSub,
  });

  final ExtensionService extensionService;
  final RunnerRpcClient runnerClient;
  final LibraryService libraryService;
  final ConcurrencyGate downloadGate;
  final ConcurrencyGate packageGate;
  final int maxPageBytes;
  final int maxPlanEntries;
  final int maxTotalDownloadBytes;
  final bool Function(String remoteRequestId) isRequestInactive;
  final Future<void> Function({
    required String remoteRequestId,
    required String status,
    required double progressPercent,
    required String stage,
    String? message,
    String? error,
    String? libraryExternalId,
    String? downloadClient,
    String? downloadId,
    bool? isAdult,
  })
  updateAndNotify;
  final Future<void> Function({
    required String providerId,
    required String externalId,
    required List<String> warnings,
  })
  maybeAutoHydrateAniList;
  final Future<void> Function({
    String? remoteRequestId,
    required FulfillmentRequestPayload request,
    required MangaWorkRecord workRecord,
    required File lastCbzFile,
    required List<String> warnings,
  })?
  maybeSubmitKeigoSub;

  /// Fetches metadata, chapters, and pages from [extension], packages each
  /// chapter into `.cbz` under [workTempDir], and dispatches completion.
  Future<void> run({
    required String remoteRequestId,
    required FulfillmentRequestPayload request,
    required InstalledExtension extension,
    required Directory workTempDir,
    String? resolvedExternalId,
  }) async {
    final targetExternalId = resolvedExternalId ?? request.externalId;
    final detailResult = await extensionService.withStagedExtension(
      extension.id,
      (stagedId) => runnerClient.getItem(
        stagedId: stagedId,
        externalId: targetExternalId,
        settings: extension.settings,
      ),
    );
    if (isRequestInactive(remoteRequestId)) {
      return;
    }

    final Set<String>? requestedChapterIds;
    if (request.options.containsKey('chapterIds') &&
        request.options['chapterIds'] != null) {
      final rawChapterIds = request.options['chapterIds'];
      if (rawChapterIds is! List) {
        throw const TerminalJobError(
          'options.chapterIds must be a list of non-empty chapter IDs.',
        );
      }
      final parsedChapterIds = rawChapterIds
          .whereType<String>()
          .map((id) => id.trim())
          .where((id) => id.isNotEmpty)
          .toSet();
      if (parsedChapterIds.isEmpty) {
        throw const TerminalJobError(
          'options.chapterIds must contain at least one non-empty chapter ID.',
        );
      }
      requestedChapterIds = parsedChapterIds;
    } else {
      requestedChapterIds = null;
    }
    final requestedChapterId = request.options['chapterId'] is String
        ? (request.options['chapterId'] as String).trim()
        : null;
    final List<RunnerChapterEntry> chapters;
    if (requestedChapterIds != null) {
      final chapterIdFilter = requestedChapterIds;
      chapters =
          detailResult.chapters
              .where(
                (chapter) => chapterIdFilter.contains(chapter.chapterId.trim()),
              )
              .toList(growable: false)
            ..sort(
              (left, right) => left.sourceOrder.compareTo(right.sourceOrder),
            );
    } else if (requestedChapterId != null && requestedChapterId.isNotEmpty) {
      chapters = detailResult.chapters
          .where((chapter) => chapter.chapterId == requestedChapterId)
          .toList(growable: false);
    } else {
      chapters = List<RunnerChapterEntry>.from(detailResult.chapters)
        ..sort((left, right) => left.sourceOrder.compareTo(right.sourceOrder));
    }
    if (chapters.isEmpty) {
      throw TerminalJobError(
        'No chapters found for "$targetExternalId" on "${extension.id}".',
      );
    }

    final seriesStatus = extractSeriesStatusFromDetail(
      detailResult.detail,
      detailResult.context,
    );
    final workExistedBefore =
        libraryService.database.works.findByKey(
          extension.id,
          request.externalId,
        ) !=
        null;

    // Check total source chapters (not filtered selection) so single-chapter
    // grabs of a multi-chapter series stay under manga/<series>/ instead of
    // being misclassified as a oneshot.
    final explicitOneshot = request.options['isOneshot'];
    final isOneshot =
        detailResult.chapters.length == 1 &&
        (explicitOneshot is bool ? explicitOneshot : true);
    final isAdult =
        request.isAdult ||
        request.options['isAdult'] == true ||
        isAdultContentRating(detailResult.detail.contentRating);

    var totalBytesDownloaded = 0;
    final warnings = <String>[];
    final usedLabels = <String>{};
    RecordedCbzPackage? lastResult;

    for (var chapterIndex = 0; chapterIndex < chapters.length; chapterIndex++) {
      if (isRequestInactive(remoteRequestId)) {
        return;
      }
      final chapter = chapters[chapterIndex];
      final chapterDir = Directory(
        resolvePathWithinRoot(
          workTempDir,
          'chapter_${chapterIndex.toString().padLeft(4, '0')}',
        ),
      );
      await chapterDir.create(recursive: true);

      try {
        final progress = 15 + ((chapterIndex / chapters.length) * 65);
        await updateAndNotify(
          remoteRequestId: remoteRequestId,
          status: 'downloading',
          progressPercent: progress,
          stage: 'downloading',
          message:
              'Fetching chapter ${chapterIndex + 1} of ${chapters.length}.',
          isAdult: isAdult,
        );
        if (isRequestInactive(remoteRequestId)) {
          return;
        }

        final pages = await downloadGate.run(() async {
          final chapterPages = await extensionService.withStagedExtension(
            extension.id,
            (stagedId) => runnerClient.getPages(
              stagedId: stagedId,
              externalId: targetExternalId,
              chapterId: chapter.chapterId,
              chapterTitle: chapter.title,
              chapterUrl: chapter.url,
              itemContext: detailResult.context,
              chapterContext: chapter.context,
              settings: extension.settings,
            ),
          );
          if (chapterPages.length > maxPlanEntries) {
            throw TerminalJobError(
              'Chapter page count exceeded limit ($maxPlanEntries).',
            );
          }
          chapterPages.sort((left, right) => left.index.compareTo(right.index));

          final width = max(4, chapterPages.length.toString().length);
          var savedPages = 0;
          for (
            var pageIndex = 0;
            pageIndex < chapterPages.length;
            pageIndex++
          ) {
            if (isRequestInactive(remoteRequestId)) {
              return savedPages;
            }
            final page = chapterPages[pageIndex];
            final remainingBytes = maxTotalDownloadBytes - totalBytesDownloaded;
            if (remainingBytes <= 0) {
              throw TerminalJobError(
                'Download exceeded total byte budget ($maxTotalDownloadBytes bytes).',
              );
            }
            final perPageLimit = min(maxPageBytes, remainingBytes);
            final int byteLength;
            final File pageFile;
            if (page.base64Data != null && page.base64Data!.isNotEmpty) {
              final List<int> bytes;
              try {
                bytes = base64Decode(page.base64Data!);
              } on FormatException {
                throw const TerminalJobError(
                  'Extension returned invalid base64 page payload.',
                );
              }
              if (bytes.length > perPageLimit) {
                throw TerminalJobError(
                  'Inline page exceeded size limit ($perPageLimit bytes).',
                );
              }
              if (bytes.length > remainingBytes) {
                throw TerminalJobError(
                  'Download exceeded total byte budget ($maxTotalDownloadBytes bytes).',
                );
              }
              final detected = detectRasterImage(bytes);
              if (detected == null) {
                throw TerminalJobError(
                  'Page ${page.index} failed raster image magic-byte verification.',
                );
              }
              byteLength = bytes.length;
              savedPages += 1;
              pageFile = File(
                resolvePathWithinRoot(
                  chapterDir,
                  '${savedPages.toString().padLeft(width, '0')}${detected.extension}',
                ),
              );
              await atomicWriteFile(pageFile, bytes);
            } else if (page.imageUrl != null && page.imageUrl!.isNotEmpty) {
              final validatedUri = validateStrictPublicHttpUrl(page.imageUrl!);
              if (validatedUri == null) {
                throw const TerminalJobError(
                  'Blocked non-public page URL returned by extension.',
                );
              }
              final tempPageFile = File(
                resolvePathWithinRoot(
                  chapterDir,
                  '.page_${(savedPages + 1).toString().padLeft(width, '0')}.tmp',
                ),
              );
              final StreamedMediaFileResult streamed;
              try {
                streamed = await runnerClient.streamMediaToFile(
                  RunnerFetchMediaRequest(
                    url: validatedUri.toString(),
                    headers: page.headers,
                    allowedHosts: <String>[validatedUri.host],
                    maxBytes: perPageLimit,
                    jpProxyPolicy: JpProxyPolicy.fallback403451,
                    requireRasterImage: true,
                  ),
                  tempPageFile,
                  maxBytes: perPageLimit,
                );
              } on UpstreamError catch (error) {
                if (error.code == 'response_size_exceeded') {
                  throw TerminalJobError(
                    remainingBytes < maxPageBytes
                        ? 'Download exceeded total byte budget ($maxTotalDownloadBytes bytes).'
                        : 'Page ${page.index} exceeded size limit ($maxPageBytes bytes).',
                  );
                }
                rethrow;
              }
              try {
                if (streamed.sizeBytes > remainingBytes) {
                  throw TerminalJobError(
                    'Download exceeded total byte budget ($maxTotalDownloadBytes bytes).',
                  );
                }
                final header = await readMagicHeader(streamed.file, length: 16);
                final detected = detectRasterImage(header);
                if (detected == null) {
                  throw TerminalJobError(
                    'Page ${page.index} failed raster image magic-byte verification.',
                  );
                }
                byteLength = streamed.sizeBytes;
                savedPages += 1;
                pageFile = File(
                  resolvePathWithinRoot(
                    chapterDir,
                    '${savedPages.toString().padLeft(width, '0')}${detected.extension}',
                  ),
                );
                await streamed.file.rename(pageFile.path);
              } catch (_) {
                if (await tempPageFile.exists()) {
                  try {
                    await tempPageFile.delete();
                  } on FileSystemException {
                    // Best-effort cleanup of invalid temp page.
                  }
                }
                rethrow;
              }
            } else {
              warnings.add('Skipped non-image page ${page.index}.');
              continue;
            }
            totalBytesDownloaded += byteLength;
          }
          return savedPages;
        });

        if (isRequestInactive(remoteRequestId)) {
          return;
        }
        if (pages == 0) {
          throw TerminalJobError(
            'Chapter "${chapter.chapterId}" yielded zero valid raster pages.',
          );
        }

        final baseTitle = chapter.title?.trim() ?? '';
        final candidateLabel = _buildChapterLabel(
          baseTitle: baseTitle,
          chapterNumber: chapter.chapterNumber,
          volumeNumber: chapter.volumeNumber,
          chapterIndex: chapterIndex,
          isMultiChapter: chapters.length > 1,
        );
        final chapterLabel = _disambiguateChapterLabel(
          candidateLabel,
          chapterIndex: chapterIndex,
          usedLabels: usedLabels,
        );
        void beforePublish() {
          if (isRequestInactive(remoteRequestId)) {
            throw const ConflictError('Request no longer active.');
          }
        }

        final result = await packageGate.run<RecordedCbzPackage?>(() async {
          if (isRequestInactive(remoteRequestId)) {
            return null;
          }
          try {
            return await libraryService.packageAndRecord(
              CbzPackageRequest(
                providerId: extension.id,
                externalId: request.externalId,
                title: detailResult.detail.title.isNotEmpty
                    ? detailResult.detail.title
                    : request.title,
                subtitle: detailResult.detail.subtitle,
                series: detailResult.detail.title.isNotEmpty
                    ? detailResult.detail.title
                    : request.title,
                chapterLabel: chapterLabel,
                chapterNumber: chapter.chapterNumber?.toString(),
                volumeNumber: chapter.volumeNumber?.toInt(),
                canonicalIds: <String, String>{
                  if (request.providerId != null &&
                      request.providerId!.trim().isNotEmpty &&
                      request.providerId!.trim() != extension.id)
                    request.providerId!.trim(): request.externalId,
                  extension.id: targetExternalId,
                },
                authors: detailResult.detail.creators.isNotEmpty
                    ? detailResult.detail.creators
                    : request.creators,
                tags: detailResult.detail.tags.isNotEmpty
                    ? detailResult.detail.tags
                    : request.tags,
                language: chapter.language ?? detailResult.detail.language,
                summary: detailResult.detail.description,
                webUrl: validateStrictPublicHttpUrl(
                  detailResult.detail.canonicalUrl ?? '',
                )?.toString(),
                isAdult: isAdult,
                isOneshot: isOneshot,
                beforePublish: beforePublish,
                sourceDirectory: chapterDir,
              ),
            );
          } on ValidationError catch (error) {
            throw TerminalJobError(error.message);
          } on ForbiddenError catch (error) {
            throw TerminalJobError(error.message);
          }
        });
        if (result != null) {
          warnings.addAll(result.warnings);
          lastResult = result;
          libraryService.database.works.mergeDownloadedChapters(
            providerId: extension.id,
            externalId: request.externalId,
            chapterKeys: <String>[
              chapter.chapterId,
              if (chapter.chapterNumber != null)
                normalizeChapterNumberKey(chapter.chapterNumber!),
            ],
            seriesStatus: seriesStatus,
          );
        }
      } finally {
        await deleteDirectoryBestEffort(chapterDir);
      }
    }

    if (isRequestInactive(remoteRequestId)) {
      return;
    }
    if (lastResult != null &&
        !workExistedBefore &&
        !isOneshot &&
        !isTerminalSeriesStatus(seriesStatus) &&
        libraryService.database.settings.getBool(
          'autoMonitorManga',
          defaultValue: false,
        )) {
      final intervalDays = parseChapterMonitorIntervalDays(
        libraryService.database.settings.get('chapterMonitorIntervalDays'),
      );
      if (intervalDays > 0) {
        final nowUtc = (libraryService.clock ?? DateTime.now)().toUtc();
        libraryService.database.works.updateMonitoringState(
          providerId: extension.id,
          externalId: request.externalId,
          monitored: true,
          nextChapterCheckAt: formatSqliteUtcTimestamp(
            nowUtc.add(Duration(days: intervalDays)),
          ),
          seriesStatus: seriesStatus,
          resetBackoff: true,
        );
      }
    }
    await maybeAutoHydrateAniList(
      providerId: extension.id,
      externalId: request.externalId,
      warnings: warnings,
    );
    if (isRequestInactive(remoteRequestId)) {
      return;
    }
    if (lastResult != null && maybeSubmitKeigoSub != null) {
      await maybeSubmitKeigoSub!(
        remoteRequestId: remoteRequestId,
        request: request,
        workRecord: lastResult.workRecord,
        lastCbzFile: lastResult.cbzFile,
        warnings: warnings,
      );
      if (isRequestInactive(remoteRequestId)) {
        return;
      }
    }
    await updateAndNotify(
      remoteRequestId: remoteRequestId,
      status: 'completed',
      progressPercent: 100,
      stage: 'completed',
      message: warnings.isEmpty
          ? 'Packaged into CBZ library.'
          : 'Packaged with warnings: ${warnings.join('; ')}',
      libraryExternalId: request.externalId,
      isAdult: isAdult,
    );
  }

  static String _buildChapterLabel({
    required String baseTitle,
    required num? chapterNumber,
    required num? volumeNumber,
    required int chapterIndex,
    required bool isMultiChapter,
  }) {
    final prefixParts = <String>[
      if (volumeNumber != null) 'Vol ${volumeNumber.toInt()}',
      if (chapterNumber != null) 'Ch $chapterNumber',
    ];
    final prefix = prefixParts.join(' ');
    if (prefix.isNotEmpty) {
      return baseTitle.isNotEmpty ? '$prefix - $baseTitle' : prefix;
    }
    if (baseTitle.isEmpty) {
      return 'Chapter ${chapterIndex + 1}';
    }
    return isMultiChapter
        ? '${(chapterIndex + 1).toString().padLeft(4, '0')} - $baseTitle'
        : baseTitle;
  }

  static const int _maxChapterFilenameBytes = 160;
  static const int _maxChapterStemBytes = 156;

  static String _disambiguateChapterLabel(
    String candidate, {
    required int chapterIndex,
    required Set<String> usedLabels,
  }) {
    String normalizedKey(String label) => sanitizeFilename(
      '$label.cbz',
      maxBytes: _maxChapterFilenameBytes,
      fallback: 'chapter.cbz',
    ).toLowerCase();

    if (usedLabels.add(normalizedKey(candidate))) {
      return candidate;
    }
    final base = candidate.trim();
    var suffix = ' (${chapterIndex + 1})';
    var disambiguated = _truncateAndAppendSuffix(base, suffix);
    var attempt = 2;
    while (!usedLabels.add(normalizedKey(disambiguated))) {
      suffix = ' (${chapterIndex + 1}-$attempt)';
      disambiguated = _truncateAndAppendSuffix(base, suffix);
      attempt += 1;
    }
    return disambiguated;
  }

  static String _truncateAndAppendSuffix(String base, String suffix) {
    final stemBudget = _maxChapterStemBytes - utf8.encode(suffix).length;
    final truncated = _truncateUtf8(base, stemBudget).trimRight();
    return '$truncated$suffix';
  }

  static String _truncateUtf8(String value, int maxBytes) {
    if (maxBytes <= 0) {
      return '';
    }
    final buffer = StringBuffer();
    var usedBytes = 0;
    for (final rune in value.runes) {
      final character = String.fromCharCode(rune);
      final byteLength = utf8.encode(character).length;
      if (usedBytes + byteLength > maxBytes) {
        break;
      }
      buffer.write(character);
      usedBytes += byteLength;
    }
    return buffer.toString();
  }
}
