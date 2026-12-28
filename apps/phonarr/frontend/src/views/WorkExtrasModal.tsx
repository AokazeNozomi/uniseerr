import { useMemo, useState } from 'react';
import { Download, FileText, FolderPlus, Image as ImageIcon, Music } from 'lucide-react';
import { formatBytes, isSafeHttpOrRelativeUrl } from '../api/client';
import type { ExtraItem, LibraryWork, WorkExtrasResponse } from '../api/types';
import { ErrorBanner, ImageLightbox, Modal, NoticeBanner } from '@uniseerr/arr-ui';

export interface WorkExtrasModalProps {
  work: LibraryWork;
  extras: WorkExtrasResponse | null;
  loading: boolean;
  error: string | null;
  notice: string | null;
  savingCbz: boolean;
  onClose: () => void;
  onSaveCbz: (work: LibraryWork) => void;
}

type ExtraFilter = 'all' | 'image' | 'text' | 'audio' | 'other';

function matchesExtraFilter(item: ExtraItem, filter: ExtraFilter): boolean {
  if (filter === 'all') return true;
  if (filter === 'text') return item.kind === 'text' || item.kind === 'pdf';
  return item.kind === filter;
}

export function WorkExtrasModal({
  work,
  extras,
  loading,
  error,
  notice,
  savingCbz,
  onClose,
  onSaveCbz,
}: WorkExtrasModalProps) {
  const [filter, setFilter] = useState<ExtraFilter>('all');
  const [lightboxIndex, setLightboxIndex] = useState<number | null>(null);
  const [failedPreviews, setFailedPreviews] = useState<ReadonlySet<string>>(() => new Set());

  const counts = useMemo(() => {
    const items = extras?.items ?? [];
    return {
      all: items.length,
      image: items.filter((item) => matchesExtraFilter(item, 'image')).length,
      text: items.filter((item) => matchesExtraFilter(item, 'text')).length,
      audio: items.filter((item) => matchesExtraFilter(item, 'audio')).length,
      other: items.filter((item) => matchesExtraFilter(item, 'other')).length,
    };
  }, [extras]);

  const filteredItems = useMemo(
    () => (extras?.items ?? []).filter((item) => matchesExtraFilter(item, filter)),
    [extras, filter],
  );

  const lightboxImages = useMemo(
    () =>
      filteredItems
        .filter(
          (item) =>
            item.kind === 'image' &&
            isSafeHttpOrRelativeUrl(item.previewUrl) &&
            !failedPreviews.has(item.id),
        )
        .map((item) => ({
          id: item.id,
          src: item.previewUrl as string,
          alt: item.name,
        })),
    [failedPreviews, filteredItems],
  );

  function markPreviewFailed(itemId: string) {
    setFailedPreviews((current) => {
      if (current.has(itemId)) return current;
      const next = new Set(current);
      next.add(itemId);
      return next;
    });
  }

  function openLightboxFor(itemId: string) {
    const index = lightboxImages.findIndex((image) => image.id === itemId);
    if (index >= 0) {
      setLightboxIndex(index);
    }
  }

  const filterOptions: Array<{ id: ExtraFilter; label: string; count: number }> = [
    { id: 'all', label: 'All', count: counts.all },
    { id: 'image', label: 'Images', count: counts.image },
    { id: 'text', label: 'Text', count: counts.text },
    { id: 'audio', label: 'Audio', count: counts.audio },
    { id: 'other', label: 'Other', count: counts.other },
  ];

  return (
    <>
      <Modal
        title={`${work.title} — Extras`}
        subtitle={work.workCode ?? undefined}
        onClose={onClose}
        dismissible={lightboxIndex === null}
        maxWidthClass="max-w-4xl"
      >
        <div className="space-y-4">
          <div className="flex flex-wrap items-center justify-between gap-3 rounded-lg border border-[#1F2638] bg-[#0B0D14] px-4 py-3">
            <div className="flex flex-wrap items-center gap-1.5" role="group" aria-label="Filter extras by file type">
              {filterOptions.map((option) => {
                const active = filter === option.id;
                return (
                  <button
                    key={option.id}
                    type="button"
                    aria-pressed={active}
                    onClick={() => {
                      setFilter(option.id);
                      setLightboxIndex(null);
                    }}
                    className={`inline-flex items-center gap-1.5 rounded-full border px-2.5 py-1 text-xs font-medium transition ${
                      active
                        ? 'border-[var(--arr-accent-border)] bg-[var(--arr-accent-soft)] text-[var(--arr-accent-text)]'
                        : 'border-[#232B40] bg-[#111520] text-slate-400 hover:text-slate-200'
                    }`}
                  >
                    <span>{option.label}</span>
                    <span className="text-[10px] opacity-80 tabular-nums">{option.count}</span>
                  </button>
                );
              })}
            </div>

            <div className="flex flex-wrap gap-2">
              {extras && isSafeHttpOrRelativeUrl(extras.cbzDownloadUrl) ? (
                <a
                  href={extras.cbzDownloadUrl}
                  download
                  className="inline-flex items-center gap-1.5 rounded-lg border border-[#2A3550] bg-[#161C2B] px-3 py-1.5 text-xs font-medium text-slate-100 transition hover:bg-[#1E263A]"
                >
                  <Download className="h-3.5 w-3.5" />
                  Download CBZ
                </a>
              ) : null}
              <button
                type="button"
                disabled={savingCbz || loading || !extras?.canSaveToDoujinshi}
                onClick={() => onSaveCbz(work)}
                className="inline-flex items-center gap-1.5 rounded-lg bg-[var(--arr-accent-btn-bg)] px-3 py-1.5 text-xs font-semibold text-[var(--arr-accent-btn-fg)] transition hover:bg-[var(--arr-accent-btn-hover)] disabled:opacity-50"
              >
                <FolderPlus className="h-3.5 w-3.5" />
                {savingCbz ? 'Saving…' : 'Save CBZ to Doujinshi'}
              </button>
            </div>
          </div>

          {error ? <ErrorBanner message={error} /> : null}
          {notice ? <NoticeBanner message={notice} /> : null}

          {loading ? (
            <div className="py-10 text-center text-sm text-slate-400">Loading extras…</div>
          ) : extras && extras.items.length === 0 ? (
            <div className="py-10 text-center text-sm text-slate-400">No extras attached to this work.</div>
          ) : filteredItems.length === 0 ? (
            <div className="py-10 text-center text-sm text-slate-400">No extras match this file type.</div>
          ) : (
            <div className="grid grid-cols-1 gap-4 sm:grid-cols-2 lg:grid-cols-3">
              {filteredItems.map((item) => {
                const previewUrl =
                  item.kind === 'image' &&
                  isSafeHttpOrRelativeUrl(item.previewUrl) &&
                  !failedPreviews.has(item.id)
                    ? item.previewUrl
                    : null;
                const downloadUrl = isSafeHttpOrRelativeUrl(item.downloadUrl) ? item.downloadUrl : null;

                return (
                  <div
                    key={item.id}
                    className="flex flex-col overflow-hidden rounded-lg border border-[#1F2638] bg-[#0B0D14]"
                  >
                    <div className="flex h-40 items-center justify-center bg-[#090B11]">
                      {previewUrl ? (
                        <button
                          type="button"
                          onClick={() => openLightboxFor(item.id)}
                          aria-label={`Preview ${item.name}`}
                          className="h-full w-full focus:outline-none focus:ring-2 focus:ring-[var(--arr-accent-ring)]"
                        >
                          <img
                            src={previewUrl}
                            alt={item.name}
                            onError={() => markPreviewFailed(item.id)}
                            className="h-full w-full object-contain transition hover:scale-[1.02]"
                            loading="lazy"
                          />
                        </button>
                      ) : item.kind === 'audio' ? (
                        <Music className="h-10 w-10 text-amber-400/60" />
                      ) : item.kind === 'image' ? (
                        <ImageIcon className="h-10 w-10 text-slate-600" />
                      ) : (
                        <FileText className="h-10 w-10 text-slate-600" />
                      )}
                    </div>
                    <div className="flex flex-1 flex-col justify-between gap-2 p-3">
                      <div className="min-w-0">
                        <p className="truncate text-xs font-medium text-slate-200" title={item.name}>
                          {item.name}
                        </p>
                        <p className="mt-0.5 text-[11px] text-slate-500">
                          {item.mimeType} · {formatBytes(item.sizeBytes)}
                        </p>
                      </div>
                      {downloadUrl ? (
                        <a
                          href={downloadUrl}
                          download={item.name}
                          rel="noopener noreferrer"
                          className="inline-flex items-center justify-center gap-1.5 rounded border border-[#263049] bg-[#141926] px-2.5 py-1.5 text-xs font-medium text-slate-200 transition hover:bg-[#1C2336]"
                        >
                          <Download className="h-3.5 w-3.5" />
                          Download
                        </a>
                      ) : (
                        <span className="text-[11px] text-rose-400">Unsafe link blocked</span>
                      )}
                    </div>
                  </div>
                );
              })}
            </div>
          )}
        </div>
      </Modal>

      {lightboxIndex !== null && lightboxImages.length > 0 ? (
        <ImageLightbox
          images={lightboxImages}
          initialIndex={lightboxIndex}
          onClose={() => setLightboxIndex(null)}
        />
      ) : null}
    </>
  );
}
