import { useCallback, useEffect, useState } from 'react';
import {
  BookOpen,
  FileText,
  Image as ImageIcon,
  Languages,
  Music,
  RefreshCw,
  Search,
  Sparkles,
  Subtitles,
} from 'lucide-react';
import { api, ApiError, normalizeKeigoSubStatus } from '../api/client';
import type { KeigoSubStatus, LibraryWork, WorkExtrasResponse } from '../api/types';
import {
  Badge,
  ErrorBanner,
  isAbortError,
  NoticeBanner,
  useBusyIds,
  useLatestRequest,
  type BadgeTone,
} from '@uniseerr/arr-ui';
import { WorkExtrasModal } from './WorkExtrasModal';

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

function workKey(work: Pick<LibraryWork, 'providerId' | 'id'>): string {
  return `${work.providerId}:${work.id}`;
}

export function LibraryView() {
  const [works, setWorks] = useState<LibraryWork[]>([]);
  const [query, setQuery] = useState('');
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(null);
  const workActionsBusy = useBusyIds();
  const cbzExportBusy = useBusyIds();
  const loadRequest = useLatestRequest();
  const extrasModalRequest = useLatestRequest();

  const [selectedWork, setSelectedWork] = useState<LibraryWork | null>(null);
  const [extras, setExtras] = useState<WorkExtrasResponse | null>(null);
  const [extrasLoading, setExtrasLoading] = useState(false);
  const [extrasError, setExtrasError] = useState<string | null>(null);
  const [extrasNotice, setExtrasNotice] = useState<string | null>(null);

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
    const key = workKey(work);
    workActionsBusy.addBusyId(key);
    setError(null);
    setNotice(null);
    try {
      const result = await api.generateSubtitles(work.id, work.providerId);
      const nextStatus: KeigoSubStatus =
        result.status && result.status.trim().length > 0
          ? normalizeKeigoSubStatus(result.status, 'queued')
          : 'queued';
      setWorks((current) =>
        current.map((item) =>
          workKey(item) === key
            ? { ...item, keigoSubStatus: nextStatus, keigoSubError: null }
            : item,
        ),
      );
      setNotice(result.message ?? `Queued KeigoSub generation for "${work.title}".`);
    } catch (caught) {
      setError(caught instanceof ApiError ? caught.message : 'Failed to queue subtitle generation.');
    } finally {
      workActionsBusy.removeBusyId(key);
    }
  }

  async function handleToggleLrcMode(work: LibraryWork) {
    const key = workKey(work);
    const nextMode: 'en-only' | 'bilingual' = work.lrcMode === 'bilingual' ? 'en-only' : 'bilingual';
    workActionsBusy.addBusyId(key);
    setError(null);
    setNotice(null);
    try {
      const result = await api.setLrcMode(work.id, nextMode, work.providerId);
      setWorks((current) =>
        current.map((item) =>
          workKey(item) === key ? { ...item, lrcMode: result.lrcMode ?? nextMode } : item,
        ),
      );
      setNotice(
        result.message ??
          `Switched "${work.title}" LRC mode to ${nextMode === 'bilingual' ? 'Bilingual' : 'English'}.`,
      );
    } catch (caught) {
      setError(caught instanceof ApiError ? caught.message : 'Failed to switch LRC mode.');
    } finally {
      workActionsBusy.removeBusyId(key);
    }
  }

  async function openExtrasModal(work: LibraryWork) {
    const handle = extrasModalRequest.begin();
    setSelectedWork(work);
    setExtras(null);
    setExtrasError(null);
    setExtrasNotice(null);
    setExtrasLoading(true);
    try {
      const data = await api.getWorkExtras(work.id, work.providerId);
      if (handle.isCurrent()) {
        setExtras(data);
      }
    } catch (caught) {
      if (handle.isCurrent() && !isAbortError(caught)) {
        setExtrasError(caught instanceof ApiError ? caught.message : 'Failed to load extras.');
      }
    } finally {
      if (handle.isCurrent()) {
        setExtrasLoading(false);
      }
    }
  }

  function closeExtrasModal() {
    extrasModalRequest.cancel();
    setSelectedWork(null);
    setExtras(null);
    setExtrasError(null);
    setExtrasNotice(null);
    setExtrasLoading(false);
  }

  async function handleSaveCbzToDoujinshi(work: LibraryWork) {
    const key = workKey(work);
    if (cbzExportBusy.isBusy(key)) {
      return;
    }
    const modalGeneration = extrasModalRequest.begin().id;
    cbzExportBusy.addBusyId(key);
    setExtrasError(null);
    setExtrasNotice(null);
    try {
      const result = await api.exportExtrasCbz(work.id, work.providerId);
      if (extrasModalRequest.isCurrent(modalGeneration)) {
        setExtrasNotice(
          result.message ?? `Saved CBZ for "${work.title}" to Doujinshi library.`,
        );
      }
    } catch (caught) {
      if (extrasModalRequest.isCurrent(modalGeneration)) {
        setExtrasError(
          caught instanceof ApiError ? caught.message : 'Failed to save CBZ to Doujinshi.',
        );
      }
    } finally {
      cbzExportBusy.removeBusyId(key);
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
              aria-label="Filter library works"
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
            const key = workKey(work);
            const subtitleBadgeInfo = keigoSubBadge(work.keigoSubStatus);
            const busy = workActionsBusy.isBusy(key);
            const nextLrcLabel = work.lrcMode === 'bilingual' ? 'Switch to EN LRC' : 'Switch to Bilingual LRC';

            return (
              <article
                key={key}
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
        <WorkExtrasModal
          work={selectedWork}
          extras={extras}
          loading={extrasLoading}
          error={extrasError}
          notice={extrasNotice}
          savingCbz={cbzExportBusy.isBusy(workKey(selectedWork))}
          onClose={closeExtrasModal}
          onSaveCbz={(work) => void handleSaveCbzToDoujinshi(work)}
        />
      ) : null}
    </div>
  );
}
