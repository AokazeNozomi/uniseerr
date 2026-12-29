import { useState } from 'react';
import { Download } from 'lucide-react';
import { Badge, ErrorBanner, ImageLightbox, Modal } from './ui';

export interface ArrCatalogItem {
  providerId: string;
  externalId: string;
  canonicalUrl?: string | null;
  title: string;
  subtitle?: string | null;
  creators?: string[];
  tags?: string[];
  language?: string | null;
  contentRating: string;
  coverRef?: string | null;
}

export interface ArrCatalogDetail extends ArrCatalogItem {
  description?: string | null;
  previewRefs?: string[];
  unitCount?: number | null;
  releaseDate?: string | null;
}

export function isAdultContentRating(rating: string): boolean {
  const lower = rating.trim().toLowerCase();
  return (
    lower === 'adult' ||
    lower === 'nsfw' ||
    lower === 'r18' ||
    lower === '18+' ||
    lower === 'erotica' ||
    lower === 'explicit' ||
    lower === 'mature'
  );
}

export interface BrowseDetailModalProps {
  selectedItem: ArrCatalogItem;
  detail: ArrCatalogDetail | null;
  coverUrl: string | null;
  loadingDetail: boolean;
  detailError: string | null;
  requesting: boolean;
  isMetadataOnly: boolean;
  inLibrary?: boolean;
  queued?: boolean;
  onClose: () => void;
  onDownload: (detail: ArrCatalogDetail) => void;
}

export function BrowseDetailModal({
  selectedItem,
  detail,
  coverUrl,
  loadingDetail,
  detailError,
  requesting,
  isMetadataOnly,
  inLibrary = false,
  queued = false,
  onClose,
  onDownload,
}: BrowseDetailModalProps) {
  const [lightboxOpen, setLightboxOpen] = useState(false);

  const displaySubtitle =
    detail?.subtitle ??
    selectedItem.subtitle ??
    (selectedItem.creators?.length ? selectedItem.creators.join(', ') : undefined);

  return (
    <>
      <Modal
        title={detail?.title ?? selectedItem.title}
        subtitle={displaySubtitle}
        onClose={onClose}
        dismissible={!requesting}
        maxWidthClass="max-w-2xl"
      >
        {loadingDetail ? (
          <div className="py-10 text-center text-sm text-slate-400">Loading details…</div>
        ) : detail ? (
          <div className="space-y-4">
            {detailError ? <ErrorBanner message={detailError} /> : null}

            {coverUrl ? (
              <button
                type="button"
                onClick={() => setLightboxOpen(true)}
                aria-label={`Preview cover for ${detail.title}`}
                className="block w-full overflow-hidden rounded-lg border border-[#1F2638] bg-[#0B0D14] transition hover:border-[var(--arr-accent-border)]"
              >
                <img
                  src={coverUrl}
                  alt={detail.title}
                  className="max-h-72 w-full object-contain"
                />
              </button>
            ) : null}

            <div className="flex flex-wrap items-center gap-2 text-xs">
              <Badge tone={isAdultContentRating(detail.contentRating) ? 'rose' : 'sky'}>
                {detail.contentRating}
              </Badge>
              {inLibrary ? <Badge tone="emerald">In Library</Badge> : null}
              {!inLibrary && queued ? <Badge tone="amber">Queued</Badge> : null}
              <Badge tone="neutral">{detail.providerId}</Badge>
              <Badge tone="neutral">{detail.externalId}</Badge>
              {detail.language ? <Badge>{detail.language}</Badge> : null}
              {detail.releaseDate ? <Badge>{detail.releaseDate}</Badge> : null}
              {typeof detail.unitCount === 'number' ? <Badge>{detail.unitCount} units</Badge> : null}
            </div>

            {detail.creators && detail.creators.length > 0 ? (
              <div className="text-xs text-slate-300">
                <span className="font-semibold text-slate-400">Creators: </span>
                {detail.creators.join(', ')}
              </div>
            ) : null}

            {detail.description ? (
              <p className="whitespace-pre-line text-sm text-slate-300">{detail.description}</p>
            ) : null}

            {detail.tags && detail.tags.length > 0 ? (
              <div className="flex flex-wrap gap-1.5">
                {detail.tags.map((tag) => (
                  <Badge key={tag}>{tag}</Badge>
                ))}
              </div>
            ) : null}

            {isMetadataOnly ? (
              <p className="rounded-lg border border-[#1F2638] bg-[#0B0D14] px-3 py-2 text-xs text-slate-400">
                Metadata-only provider — download unavailable.
              </p>
            ) : null}

            <div className="flex justify-end gap-2 border-t border-[#1F2638] pt-4">
              <button
                type="button"
                disabled={requesting}
                onClick={onClose}
                className="rounded-lg border border-[#263049] bg-[#141926] px-4 py-2 text-sm font-medium text-slate-200 transition hover:bg-[#1C2336] disabled:opacity-50"
              >
                Close
              </button>
              <button
                type="button"
                disabled={requesting || isMetadataOnly || inLibrary || queued}
                onClick={() => onDownload(detail)}
                className="inline-flex items-center gap-1.5 rounded-lg bg-[var(--arr-accent-btn-bg)] px-4 py-2 text-sm font-semibold text-[var(--arr-accent-btn-fg)] transition hover:bg-[var(--arr-accent-btn-hover)] disabled:opacity-50"
              >
                <Download className="h-4 w-4" />
                {requesting
                  ? 'Queueing…'
                  : inLibrary
                    ? 'In Library'
                    : queued
                      ? 'Queued'
                      : 'Download'}
              </button>
            </div>
          </div>
        ) : (
          <div className="space-y-4">
            {detailError ? (
              <ErrorBanner message={detailError} />
            ) : (
              <p className="py-6 text-center text-sm text-slate-400">Unable to load details.</p>
            )}
            <div className="flex justify-end border-t border-[#1F2638] pt-4">
              <button
                type="button"
                disabled={requesting}
                onClick={onClose}
                className="rounded-lg border border-[#263049] bg-[#141926] px-4 py-2 text-sm font-medium text-slate-200 transition hover:bg-[#1C2336] disabled:opacity-50"
              >
                Close
              </button>
            </div>
          </div>
        )}
      </Modal>

      {lightboxOpen && coverUrl ? (
        <ImageLightbox
          images={[{ src: coverUrl, alt: detail?.title ?? selectedItem.title }]}
          onClose={() => setLightboxOpen(false)}
        />
      ) : null}
    </>
  );
}
