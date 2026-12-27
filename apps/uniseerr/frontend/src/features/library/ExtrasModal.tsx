import { useQuery } from '@tanstack/react-query';
import { FileText } from 'lucide-react';
import { apiFetch } from '../../core/api/client';
import { safeExternalUrl, type ExtraAsset, type LibraryItem } from '../../core/api/types';
import { EmptyState } from '../../core/ui/EmptyState';
import { LoadingState } from '../../core/ui/LoadingState';
import { ModalDialog } from '../../core/ui/ModalDialog';
import { QueryErrorBanner } from '../../core/ui/QueryErrorBanner';

export function ExtrasModal({
  item,
  onClose,
}: {
  item: LibraryItem | null;
  onClose: () => void;
}) {
  const extrasQuery = useQuery({
    queryKey: ['library-extras', item?.id],
    enabled: Boolean(item),
    queryFn: () =>
      apiFetch<{ items: ExtraAsset[] }>(`/api/v1/library/${encodeURIComponent(item!.id)}/extras`),
  });

  const extras = extrasQuery.data?.items ?? [];

  return (
    <ModalDialog
      open={Boolean(item)}
      title={item ? `Extras — ${item.title}` : 'Extras'}
      onClose={onClose}
      maxWidthClass="max-w-4xl"
    >
      {extrasQuery.isLoading ? (
        <LoadingState label="Loading extras via UniSeerr proxy…" />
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
          description="The connected fulfillment service did not expose bonus scripts or artwork for this item."
        />
      ) : (
        <div className="grid gap-4 sm:grid-cols-2 lg:grid-cols-3">
          {extras.map((extra) => {
            const safeUrl = safeExternalUrl(extra.url);
            const isImage = extra.mimeType?.startsWith('image/') || extra.kind === 'image';
            return (
              <div
                key={extra.id}
                className="overflow-hidden rounded-xl border border-slate-700/70 bg-[#0b0f19]"
              >
                {isImage && safeUrl ? (
                  <img src={safeUrl} alt={extra.title} className="aspect-video w-full object-cover" />
                ) : (
                  <div className="flex aspect-video items-center justify-center bg-slate-900 text-slate-500">
                    <FileText className="h-8 w-8" aria-hidden="true" />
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
                      className="rounded-lg bg-indigo-600/25 px-2.5 py-1 text-[11px] font-medium text-indigo-200 hover:bg-indigo-600/40"
                    >
                      Open
                    </a>
                  ) : null}
                </div>
              </div>
            );
          })}
        </div>
      )}
    </ModalDialog>
  );
}
