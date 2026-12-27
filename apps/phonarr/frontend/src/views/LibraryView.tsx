import { useCallback, useEffect, useRef, useState } from 'react';
import {
  BookOpen,
  Download,
  FileText,
  FolderPlus,
  Image as ImageIcon,
  Languages,
  Music,
  RefreshCw,
  Search,
  Sparkles,
  Subtitles,
} from 'lucide-react';
import { api, ApiError, formatBytes, isSafeHttpOrRelativeUrl } from '../api/client';
import type { KeigoSubStatus, LibraryWork, WorkExtrasResponse } from '../api/types';
import {
  Badge,
  ErrorBanner,
  isAbortError,
  Modal,
  NoticeBanner,
  useLatestRequest,
  type BadgeTone,
} from '@uniseerr/arr-ui';

function keigoSubBadge(status: KeigoSubStatus): { label: string; tone: BadgeTone } {
  switch (status) {
    case 'ready':
      return { label: 'KeigoSub: Ready', tone: 'emerald' };
    case 'queued':
      return { label: 'KeigoSub: Queued', tone: 'amber' };
    case 'processing':
      return { label: 'KeigoSub: Processing', tone: 'sky' };
    case 'error':
      return { label: 'KeigoSub: Error', tone: 'rose' };
    case 'unavailable':
      return { label: 'KeigoSub: Offline', tone: 'neutral' };
    case 'none':
    default:
      return { label: 'KeigoSub: Not Generated', tone: 'neutral' };
  }
}

export function LibraryView() {
  const [works, setWorks] = useState<LibraryWork[]>([]);
  const [query, setQuery] = useState('');
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(null);
  const [busyWorkIds, setBusyWorkIds] = useState<Set<string>>(() => new Set());
  const loadRequest = useLatestRequest();
  const extrasRequestIdRef = useRef(0);

  function setWorkBusy(workId: string, busy: boolean) {
    setBusyWorkIds((current) => {
      const next = new Set(current);
      if (busy) {
        next.add(workId);
      } else {
        next.delete(workId);
      }
      return next;
    });
  }

  const [selectedWork, setSelectedWork] = useState<LibraryWork | null>(null);
  const [extras, setExtras] = useState<WorkExtrasResponse | null>(null);
  const [extrasLoading, setExtrasLoading] = useState(false);
  const [extrasError, setExtrasError] = useState<string | null>(null);
  const [savingCbz, setSavingCbz] = useState(false);

  const loadLibrary = useCallback(async () => {
    const handle = loadRequest.begin();
    setLoading(true);
    setError(null);
    try {
      const items = await api.getLibrary();
      if (!handle.isCurrent()) return;
      setWorks(items);
    } catch (caught) {
      if (!handle.isCurrent() || isAbortError(caught)) return;
      setError(caught instanceof ApiError ? caught.message : 'Failed to load library.');
    } finally {
      if (handle.isCurrent()) {
        setLoading(false);
      }
    }
  }, [loadRequest]);

  useEffect(() => {
    void loadLibrary();
  }, [loadLibrary]);

  async function handleGenerateSubtitles(work: LibraryWork) {
    setWorkBusy(work.id, true);
    setError(null);
    setNotice(null);
    try {
      const result = await api.generateSubtitles(work.id);
      setWorks((current) =>
        current.map((item) =>
          item.id === work.id
            ? { ...item, keigoSubStatus: (result.status as KeigoSubStatus | undefined) ?? 'queued' }
            : item,
        ),
      );
      setNotice(result.message ?? `Queued KeigoSub generation for "${work.title}".`);
    } catch (caught) {
      setError(caught instanceof ApiError ? caught.message : 'Failed to queue subtitle generation.');
    } finally {
      setWorkBusy(work.id, false);
    }
  }

  async function handleToggleLrcMode(work: LibraryWork) {
    const nextMode: 'en-only' | 'bilingual' = work.lrcMode === 'bilingual' ? 'en-only' : 'bilingual';
    setWorkBusy(work.id, true);
    setError(null);
    setNotice(null);
    try {
      const result = await api.setLrcMode(work.id, nextMode);
      setWorks((current) =>
        current.map((item) =>
          item.id === work.id ? { ...item, lrcMode: result.lrcMode ?? nextMode } : item,
        ),
      );
      setNotice(
        result.message ??
          `Switched "${work.title}" LRC mode to ${nextMode === 'bilingual' ? 'Bilingual' : 'English'}.`,
      );
    } catch (caught) {
      setError(caught instanceof ApiError ? caught.message : 'Failed to switch LRC mode.');
    } finally {
      setWorkBusy(work.id, false);
    }
  }

  async function openExtrasModal(work: LibraryWork) {
    const requestId = ++extrasRequestIdRef.current;
    setSelectedWork(work);
    setExtras(null);
    setExtrasError(null);
    setExtrasLoading(true);
    try {
      const data = await api.getWorkExtras(work.id);
      if (extrasRequestIdRef.current === requestId) {
        setExtras(data);
      }
    } catch (caught) {
      if (extrasRequestIdRef.current === requestId) {
        setExtrasError(caught instanceof ApiError ? caught.message : 'Failed to load extras.');
      }
    } finally {
      if (extrasRequestIdRef.current === requestId) {
        setExtrasLoading(false);
      }
    }
  }

  function closeExtrasModal() {
    extrasRequestIdRef.current += 1;
    setSelectedWork(null);
    setExtras(null);
    setExtrasError(null);
    setExtrasLoading(false);
  }

  async function handleSaveCbzToDoujinshi(work: LibraryWork) {
    setSavingCbz(true);
    setExtrasError(null);
    setNotice(null);
    try {
      const result = await api.exportExtrasCbz(work.id);
      setNotice(result.message ?? `Saved CBZ for "${work.title}" to Doujinshi library.`);
    } catch (caught) {
      setExtrasError(caught instanceof ApiError ? caught.message : 'Failed to save CBZ to Doujinshi.');
    } finally {
      setSavingCbz(false);
    }
  }

  const normalizedQuery = query.trim().toLowerCase();
  const filteredWorks = normalizedQuery
    ? works.filter(
        (work) =>
          work.title.toLowerCase().includes(normalizedQuery) ||
          (work.circle ?? '').toLowerCase().includes(normalizedQuery) ||
          (work.workCode ?? '').toLowerCase().includes(normalizedQuery),
      )
    : works;

  return (
    <div className="space-y-6">
      <div className="flex flex-col gap-4 sm:flex-row sm:items-end sm:justify-between">
        <div>
          <h1 className="text-2xl font-semibold tracking-tight text-white">Library</h1>
          <p className="mt-1 text-sm text-slate-400">
            Voiceworks and ASMR collections with scripts, extras, and optional KeigoSub subtitle controls.
          </p>
        </div>
        <div className="flex items-center gap-2">
          <div className="relative">
            <Search className="pointer-events-none absolute top-1/2 left-3 h-4 w-4 -translate-y-1/2 text-slate-500" />
            <input
              type="search"
              value={query}
              onChange={(event) => setQuery(event.target.value)}
              placeholder="Filter works…"
              className="w-56 rounded-lg border border-[#232B40] bg-[#111520] py-2 pr-3 pl-9 text-sm text-white placeholder-slate-500 focus:border-indigo-500 focus:outline-none"
            />
          </div>
          <button
            type="button"
            onClick={() => void loadLibrary()}
            disabled={loading}
            className="inline-flex items-center gap-2 rounded-lg border border-[#232B40] bg-[#111520] px-3 py-2 text-sm font-medium text-slate-200 transition hover:bg-[#192033] disabled:opacity-50"
          >
            <RefreshCw className={`h-4 w-4 ${loading ? 'animate-spin' : ''}`} />
            Refresh
          </button>
        </div>
      </div>

      {error ? <ErrorBanner message={error} /> : null}
      {notice ? <NoticeBanner message={notice} /> : null}

      {loading && works.length === 0 ? (
        <div className="rounded-xl border border-[#1F2638] bg-[#111520] p-10 text-center text-sm text-slate-400">
          Loading library…
        </div>
      ) : filteredWorks.length === 0 ? (
        <div className="rounded-xl border border-[#1F2638] bg-[#111520] p-10 text-center">
          <Music className="mx-auto mb-3 h-8 w-8 text-slate-600" />
          <p className="text-sm font-medium text-slate-300">No library works found</p>
          <p className="mt-1 text-xs text-slate-500">
            {normalizedQuery
              ? 'Try clearing your search filter.'
              : 'Import audio works via Prowlarr or a trusted extension to see them here.'}
          </p>
        </div>
      ) : (
        <div className="grid grid-cols-1 gap-4 lg:grid-cols-2">
          {filteredWorks.map((work) => {
            const subtitleBadgeInfo = keigoSubBadge(work.keigoSubStatus);
            const busy = busyWorkIds.has(work.id);
            const nextLrcLabel = work.lrcMode === 'bilingual' ? 'Switch to EN LRC' : 'Switch to Bilingual LRC';

            return (
              <article
                key={work.id}
                className="flex flex-col justify-between gap-4 rounded-xl border border-[#1F2638] bg-[#111520] p-5 transition hover:border-[#2C3754]"
              >
                <div className="flex gap-4">
                  <div className="flex h-20 w-20 shrink-0 items-center justify-center overflow-hidden rounded-lg border border-[#232B40] bg-[#0B0D14]">
                    <Music className="h-7 w-7 text-indigo-400/70" />
                  </div>

                  <div className="min-w-0 flex-1">
                    <div className="flex flex-wrap items-center gap-2">
                      {work.workCode ? <Badge tone="indigo">{work.workCode}</Badge> : null}
                      {work.format ? <Badge>{work.format.toUpperCase()}</Badge> : null}
                      <Badge tone={subtitleBadgeInfo.tone}>
                        <Sparkles className="h-3 w-3" />
                        {subtitleBadgeInfo.label}
                      </Badge>
                    </div>
                    <h2 className="mt-2 truncate text-base font-semibold text-white">{work.title}</h2>
                    {work.circle ? <p className="truncate text-xs text-slate-400">{work.circle}</p> : null}

                    <div className="mt-3 flex flex-wrap gap-2 text-xs text-slate-300">
                      <span className="inline-flex items-center gap-1 rounded bg-[#181E2E] px-2 py-1 tabular-nums">
                        <Music className="h-3 w-3 text-slate-400" />
                        {work.trackCount} tracks
                      </span>
                      <span className="inline-flex items-center gap-1 rounded bg-[#181E2E] px-2 py-1">
                        <FileText className="h-3 w-3 text-slate-400" />
                        {work.hasScripts ? 'Scripts' : 'No scripts'}
                      </span>
                      <span className="inline-flex items-center gap-1 rounded bg-[#181E2E] px-2 py-1 tabular-nums">
                        <ImageIcon className="h-3 w-3 text-slate-400" />
                        {work.extrasCount} extras
                      </span>
                      <span className="inline-flex items-center gap-1 rounded bg-[#181E2E] px-2 py-1">
                        <Languages className="h-3 w-3 text-slate-400" />
                        LRC:{' '}
                        {work.lrcMode === 'bilingual'
                          ? 'Bilingual'
                          : work.lrcMode === 'en-only'
                            ? 'EN'
                            : work.lrcMode.toUpperCase()}
                      </span>
                    </div>
                    {work.keigoSubError ? (
                      <p className="mt-2 text-xs text-rose-300">{work.keigoSubError}</p>
                    ) : null}
                  </div>
                </div>

                <div className="flex flex-wrap gap-2 border-t border-[#1F2638] pt-3">
                  <button
                    type="button"
                    disabled={busy}
                    onClick={() => void handleGenerateSubtitles(work)}
                    className="inline-flex items-center gap-1.5 rounded-lg bg-indigo-600 px-3 py-1.5 text-xs font-semibold text-white transition hover:bg-indigo-500 disabled:opacity-50"
                  >
                    <Subtitles className="h-3.5 w-3.5" />
                    Generate Subs
                  </button>
                  <button
                    type="button"
                    disabled={busy}
                    onClick={() => void handleToggleLrcMode(work)}
                    className="inline-flex items-center gap-1.5 rounded-lg border border-[#2A3550] bg-[#161C2B] px-3 py-1.5 text-xs font-medium text-slate-200 transition hover:bg-[#1E263A] disabled:opacity-50"
                  >
                    <Languages className="h-3.5 w-3.5" />
                    {nextLrcLabel}
                  </button>
                  <button
                    type="button"
                    onClick={() => void openExtrasModal(work)}
                    className="inline-flex items-center gap-1.5 rounded-lg border border-[#2A3550] bg-[#161C2B] px-3 py-1.5 text-xs font-medium text-slate-200 transition hover:bg-[#1E263A]"
                  >
                    <BookOpen className="h-3.5 w-3.5" />
                    Extras Gallery
                  </button>
                </div>
              </article>
            );
          })}
        </div>
      )}

      {selectedWork ? (
        <Modal
          title={`${selectedWork.title} — Extras`}
          subtitle={selectedWork.workCode ?? undefined}
          onClose={closeExtrasModal}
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
                  disabled={savingCbz || extrasLoading || !extras?.canSaveToDoujinshi}
                  onClick={() => void handleSaveCbzToDoujinshi(selectedWork)}
                  className="inline-flex items-center gap-1.5 rounded-lg bg-indigo-600 px-3 py-1.5 text-xs font-semibold text-white transition hover:bg-indigo-500 disabled:opacity-50"
                >
                  <FolderPlus className="h-3.5 w-3.5" />
                  {savingCbz ? 'Saving…' : 'Save CBZ to Doujinshi'}
                </button>
              </div>
            </div>

            {extrasError ? <ErrorBanner message={extrasError} /> : null}

            {extrasLoading ? (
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
      ) : null}
    </div>
  );
}
