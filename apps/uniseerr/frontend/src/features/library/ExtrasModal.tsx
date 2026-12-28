import { useQuery } from '@tanstack/react-query';
import { FileText, Headphones, Image as ImageIcon } from 'lucide-react';
import { useEffect, useMemo, useState } from 'react';
import { apiFetch } from '../../core/api/client';
import { safeExternalUrl, type ExtraAsset, type LibraryItem } from '../../core/api/types';
import { EmptyState } from '../../core/ui/EmptyState';
import { ImageLightbox } from '../../core/ui/ImageLightbox';
import { LoadingState } from '../../core/ui/LoadingState';
import { ModalDialog } from '../../core/ui/ModalDialog';
import { QueryErrorBanner } from '../../core/ui/QueryErrorBanner';

type ExtraCategory = 'all' | 'image' | 'audio' | 'document' | 'other';

const CATEGORY_LABELS: Record<ExtraCategory, string> = {
  all: 'All',
  image: 'Images',
  audio: 'Audio',
  document: 'Documents',
  other: 'Other',
};

function classifyExtraCategory(extra: ExtraAsset): Exclude<ExtraCategory, 'all'> {
  const mime = (extra.mimeType ?? '').toLowerCase();
  const kind = extra.kind.toLowerCase();
  if (mime.startsWith('image/') || kind === 'image' || kind === 'artwork' || kind === 'cover') {
    return 'image';
  }
  if (mime.startsWith('audio/') || kind === 'audio') {
    return 'audio';
  }
  if (
    mime === 'application/pdf' ||
    mime.startsWith('text/') ||
    kind === 'document' ||
    kind === 'script' ||
    kind === 'pdf' ||
    kind === 'text'
  ) {
    return 'document';
  }
  return 'other';
}

export function ExtrasModal({
  item,
  onClose,
}: {
  item: LibraryItem | null;
  onClose: () => void;
}) {
  const [category, setCategory] = useState<ExtraCategory>('all');
  const [lightboxAsset, setLightboxAsset] = useState<{ src: string; alt: string } | null>(null);

  useEffect(() => {
    setCategory('all');
    setLightboxAsset(null);
  }, [item?.id]);

  const extrasQuery = useQuery({
    queryKey: ['library-extras', item?.id],
    enabled: Boolean(item),
    queryFn: () =>
      apiFetch<{ items: ExtraAsset[] }>(`/api/v1/library/${encodeURIComponent(item!.id)}/extras`),
  });

  const extras = useMemo(
    () => (Array.isArray(extrasQuery.data?.items) ? extrasQuery.data.items : []),
    [extrasQuery.data],
  );

  const availableCategories = useMemo<ExtraCategory[]>(() => {
    const present = new Set<Exclude<ExtraCategory, 'all'>>();
    for (const extra of extras) {
      present.add(classifyExtraCategory(extra));
    }
    if (present.size <= 1) {
      return [];
    }
    const ordered: Exclude<ExtraCategory, 'all'>[] = ['image', 'audio', 'document', 'other'];
    return ['all', ...ordered.filter((entry) => present.has(entry))];
  }, [extras]);

  const filteredExtras = useMemo(() => {
    if (category === 'all') {
      return extras;
    }
    return extras.filter((extra) => classifyExtraCategory(extra) === category);
  }, [extras, category]);

  return (
    <>
      <ModalDialog
        open={Boolean(item)}
        title={item ? `Extras — ${item.title}` : 'Extras'}
        onClose={onClose}
        dismissible={lightboxAsset === null}
        maxWidthClass="max-w-4xl"
      >
        {extrasQuery.isLoading ? (
          <LoadingState label="Loading extras…" />
        ) : extrasQuery.isError ? (
          <QueryErrorBanner
            error={extrasQuery.error}
            fallbackMessage="Unable to load extras."
            onRetry={() => void extrasQuery.refetch()}
          />
        ) : extras.length === 0 ? (
          <EmptyState
            icon={FileText}
            title="No extras available"
            description="The connected service did not expose bonus scripts or artwork for this item."
          />
        ) : (
          <div className="space-y-4">
            {availableCategories.length > 0 ? (
              <div className="flex flex-wrap gap-2" role="tablist" aria-label="Extra file type">
                {availableCategories.map((entry) => {
                  const active = category === entry;
                  return (
                    <button
                      key={entry}
                      type="button"
                      role="tab"
                      aria-selected={active}
                      onClick={() => setCategory(entry)}
                      className={`rounded-full px-3.5 py-1 text-xs font-semibold transition ${
                        active
                          ? 'bg-sky-600 text-white'
                          : 'border border-slate-700/80 bg-[#0b0f19] text-slate-300 hover:text-white'
                      }`}
                    >
                      {CATEGORY_LABELS[entry]}
                    </button>
                  );
                })}
              </div>
            ) : null}

            <div className="grid gap-4 sm:grid-cols-2 lg:grid-cols-3">
              {filteredExtras.map((extra) => {
                const safeUrl = safeExternalUrl(extra.url);
                const extraCategory = classifyExtraCategory(extra);
                const isImage = extraCategory === 'image';

                return (
                  <div
                    key={extra.id}
                    className="overflow-hidden rounded-xl border border-slate-700/70 bg-[#0b0f19]"
                  >
                    {isImage && safeUrl ? (
                      <button
                        type="button"
                        onClick={() => setLightboxAsset({ src: safeUrl, alt: extra.title })}
                        aria-label={`Preview ${extra.title}`}
                        className="group relative block aspect-video w-full overflow-hidden bg-slate-900 focus:outline-none focus-visible:ring-2 focus-visible:ring-sky-400"
                      >
                        <img
                          src={safeUrl}
                          alt={extra.title}
                          className="h-full w-full object-cover transition duration-300 group-hover:scale-[1.03]"
                        />
                        <span className="pointer-events-none absolute inset-0 flex items-center justify-center bg-slate-950/0 text-white opacity-0 transition group-hover:bg-slate-950/35 group-hover:opacity-100">
                          <ImageIcon className="h-5 w-5" aria-hidden="true" />
                        </span>
                      </button>
                    ) : (
                      <div className="flex aspect-video items-center justify-center bg-slate-900 text-slate-500">
                        {extraCategory === 'audio' ? (
                          <Headphones className="h-8 w-8" aria-hidden="true" />
                        ) : (
                          <FileText className="h-8 w-8" aria-hidden="true" />
                        )}
                      </div>
                    )}
                    <div className="flex items-center justify-between gap-2 p-3">
                      <div className="min-w-0">
                        <p className="truncate text-xs font-medium text-white">{extra.title}</p>
                        <p className="text-[11px] uppercase text-slate-400">{extra.kind}</p>
                      </div>
                      {safeUrl ? (
                        <a
                          href={safeUrl}
                          target="_blank"
                          rel="noreferrer noopener"
                          className="shrink-0 rounded-lg bg-sky-500/20 px-2.5 py-1 text-[11px] font-medium text-sky-200 transition hover:bg-sky-500/35"
                        >
                          Open
                        </a>
                      ) : null}
                    </div>
                  </div>
                );
              })}
            </div>
          </div>
        )}
      </ModalDialog>

      <ImageLightbox
        open={lightboxAsset !== null}
        src={lightboxAsset?.src ?? ''}
        alt={lightboxAsset?.alt ?? ''}
        onClose={() => setLightboxAsset(null)}
      />
    </>
  );
}
