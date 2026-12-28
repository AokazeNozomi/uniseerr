import { Download, FileText, FolderPlus } from 'lucide-react';
import { formatBytes, isSafeHttpOrRelativeUrl } from '../api/client';
import type { LibraryWork, WorkExtrasResponse } from '../api/types';
import { ErrorBanner, Modal, NoticeBanner } from '@uniseerr/arr-ui';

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
  return (
    <Modal
      title={`${work.title} — Extras`}
      subtitle={work.workCode ?? undefined}
      onClose={onClose}
      maxWidthClass="max-w-4xl"
    >
      <div className="space-y-4">
        <div className="flex flex-wrap items-center justify-between gap-3 rounded-lg border border-[#1F2638] bg-[#0B0D14] px-4 py-3">
          <div className="text-xs text-slate-400">
            Export bundled artwork and booklets as a CBZ archive or send directly to your Doujinshi library.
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
              className="inline-flex items-center gap-1.5 rounded-lg bg-indigo-600 px-3 py-1.5 text-xs font-semibold text-white transition hover:bg-indigo-500 disabled:opacity-50"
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
        ) : extras ? (
          <div className="grid grid-cols-1 gap-4 sm:grid-cols-2 lg:grid-cols-3">
            {extras.items.map((item) => {
              const previewUrl = isSafeHttpOrRelativeUrl(item.previewUrl) ? item.previewUrl : null;
              const downloadUrl = isSafeHttpOrRelativeUrl(item.downloadUrl) ? item.downloadUrl : null;

              return (
                <div
                  key={item.id}
                  className="flex flex-col overflow-hidden rounded-lg border border-[#1F2638] bg-[#0B0D14]"
                >
                  <div className="flex h-40 items-center justify-center bg-[#090B11]">
                    {item.kind === 'image' && previewUrl ? (
                      <img
                        src={previewUrl}
                        alt={item.name}
                        className="h-full w-full object-contain"
                        loading="lazy"
                      />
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
        ) : null}
      </div>
    </Modal>
  );
}
