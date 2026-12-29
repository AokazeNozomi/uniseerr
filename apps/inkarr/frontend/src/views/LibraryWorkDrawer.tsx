import { BookOpen, FileCode2, Layers, RefreshCw } from 'lucide-react';
import { Badge, SlideOverDrawer, ToggleSwitch, type BadgeTone } from '@uniseerr/arr-ui';
import { isSafeHttpOrRelativeUrl } from '../api/client';
import type { HydrationStatus, LibraryWork } from '../api/types';

export function metadataStatusBadge(status: HydrationStatus): {
  label: string;
  tone: BadgeTone;
} {
  switch (status) {
    case 'hydrated':
      return { label: 'Matched', tone: 'emerald' };
    case 'pending':
      return { label: 'Pending', tone: 'amber' };
    case 'error':
      return { label: 'Metadata Error', tone: 'rose' };
    case 'unmatched':
      return { label: 'Unmatched', tone: 'sky' };
    case 'missing':
    default:
      return { label: 'No Metadata', tone: 'neutral' };
  }
}

export interface LibraryWorkDrawerProps {
  work: LibraryWork;
  busy: boolean;
  coverFailed: boolean;
  onCoverError: (url: string) => void;
  onRefreshMetadata: (work: LibraryWork) => void;
  onReinjectComicInfo: (work: LibraryWork) => void;
  onToggleMonitoring: (work: LibraryWork, monitored: boolean) => void;
  onCheckUpdates: (work: LibraryWork) => void;
  onClose: () => void;
}

export function LibraryWorkDrawer({
  work,
  busy,
  coverFailed,
  onCoverError,
  onRefreshMetadata,
  onReinjectComicInfo,
  onToggleMonitoring,
  onCheckUpdates,
  onClose,
}: LibraryWorkDrawerProps) {
  const statusInfo = metadataStatusBadge(work.hydrationStatus);
  const safeCover = isSafeHttpOrRelativeUrl(work.coverUrl) ? work.coverUrl : null;
  const canonicalEntries = Object.entries(work.canonicalIds);

  return (
    <SlideOverDrawer
      title={work.title}
      subtitle={work.author ?? undefined}
      onClose={onClose}
      widthClass="max-w-lg"
    >
      <div className="space-y-5">
        <div className="flex gap-4">
          <div className="flex aspect-[2/3] w-28 shrink-0 items-center justify-center overflow-hidden rounded-lg border border-[#232B40] bg-[#0B0D14]">
            {safeCover && !coverFailed ? (
              <img
                src={safeCover}
                alt={work.title}
                decoding="async"
                onError={() => onCoverError(safeCover)}
                className="h-full w-full object-cover"
              />
            ) : (
              <BookOpen className="h-8 w-8 text-emerald-400/60" />
            )}
          </div>

          <div className="min-w-0 flex-1 space-y-3">
            <div className="flex flex-wrap items-center gap-1.5">
              <Badge tone={statusInfo.tone}>{statusInfo.label}</Badge>
              {work.monitored ? <Badge tone="emerald">Monitored</Badge> : null}
              {work.isAdult ? <Badge tone="rose">18+</Badge> : null}
              {work.format ? <Badge tone="neutral">{work.format.toUpperCase()}</Badge> : null}
              {work.hasComicInfo ? <Badge tone="sky">ComicInfo.xml</Badge> : null}
            </div>

            <div className="grid grid-cols-2 gap-2">
              <div className="rounded-lg border border-[#1F2638] bg-[#0B0D14] px-3 py-2">
                <p className="text-[11px] uppercase tracking-wide text-slate-500">Chapters</p>
                <p className="mt-0.5 flex items-center gap-1.5 text-sm font-semibold text-white tabular-nums">
                  <BookOpen className="h-3.5 w-3.5 text-slate-400" />
                  {work.chapterCount}
                </p>
              </div>
              <div className="rounded-lg border border-[#1F2638] bg-[#0B0D14] px-3 py-2">
                <p className="text-[11px] uppercase tracking-wide text-slate-500">Pages</p>
                <p className="mt-0.5 flex items-center gap-1.5 text-sm font-semibold text-white tabular-nums">
                  <Layers className="h-3.5 w-3.5 text-slate-400" />
                  {work.pageCount}
                </p>
              </div>
            </div>
          </div>
        </div>

        <div className="flex flex-wrap gap-2">
          <button
            type="button"
            disabled={busy}
            onClick={() => onRefreshMetadata(work)}
            className="inline-flex flex-1 items-center justify-center gap-1.5 rounded-lg bg-[var(--arr-accent-btn-bg)] px-3.5 py-2 text-xs font-semibold text-[var(--arr-accent-btn-fg)] transition hover:bg-[var(--arr-accent-btn-hover)] disabled:opacity-50"
          >
            <RefreshCw className={`h-3.5 w-3.5 ${busy ? 'animate-spin' : ''}`} />
            Refresh Metadata
          </button>
          <button
            type="button"
            disabled={busy}
            onClick={() => onReinjectComicInfo(work)}
            className="inline-flex flex-1 items-center justify-center gap-1.5 rounded-lg border border-[#2A3550] bg-[#161C2B] px-3.5 py-2 text-xs font-medium text-slate-200 transition hover:bg-[#1E263A] disabled:opacity-50"
          >
            <FileCode2 className="h-3.5 w-3.5" />
            Re-inject ComicInfo
          </button>
        </div>

        <section className="space-y-3 rounded-lg border border-[#1F2638] bg-[#0B0D14] p-3">
          <div className="flex flex-wrap items-center justify-between gap-2">
            <ToggleSwitch
              label="Monitor New Chapters"
              checked={work.monitored}
              disabled={busy}
              onChange={(checked) => onToggleMonitoring(work, checked)}
            />
            <button
              type="button"
              disabled={busy}
              onClick={() => onCheckUpdates(work)}
              className="inline-flex items-center gap-1.5 rounded-lg border border-[#2A3550] bg-[#161C2B] px-3 py-1.5 text-xs font-medium text-slate-200 transition hover:bg-[#1E263A] disabled:opacity-50"
            >
              <RefreshCw className={`h-3.5 w-3.5 ${busy ? 'animate-spin' : ''}`} />
              Check Now
            </button>
          </div>
          {work.seriesStatus || work.lastChapterCheckAt || work.nextChapterCheckAt ? (
            <p className="text-[11px] text-slate-400">
              {[
                work.seriesStatus ? `Status: ${work.seriesStatus}` : null,
                work.lastChapterCheckAt ? `Last checked: ${work.lastChapterCheckAt}` : null,
                work.nextChapterCheckAt ? `Next check: ${work.nextChapterCheckAt}` : null,
              ]
                .filter(Boolean)
                .join(' · ')}
            </p>
          ) : null}
        </section>

        {work.hydrationError ? (
          <section className="rounded-lg border border-rose-500/35 bg-rose-500/10 p-3">
            <h3 className="text-xs font-semibold uppercase tracking-wide text-rose-300">
              Metadata Error
            </h3>
            <p className="mt-1 text-xs text-rose-100">{work.hydrationError}</p>
          </section>
        ) : null}

        <section className="space-y-2 border-t border-[#1F2638] pt-4">
          <h3 className="text-xs font-semibold uppercase tracking-wide text-slate-400">
            Canonical IDs
          </h3>
          {canonicalEntries.length > 0 ? (
            <dl className="flex flex-wrap gap-1.5">
              {canonicalEntries.map(([key, value]) => (
                <div
                  key={`${key}-${value}`}
                  className="inline-flex items-center gap-1 rounded border border-[#263049] bg-[#0B0D14] px-2 py-1 font-mono text-[11px] text-emerald-200"
                >
                  <dt className="text-slate-400">{key}:</dt>
                  <dd>{value}</dd>
                </div>
              ))}
            </dl>
          ) : (
            <p className="text-xs text-slate-500">No canonical IDs recorded.</p>
          )}
        </section>

        {work.relativePath ? (
          <section className="space-y-1.5 border-t border-[#1F2638] pt-4">
            <h3 className="text-xs font-semibold uppercase tracking-wide text-slate-400">
              Relative Path
            </h3>
            <p className="break-all rounded-lg border border-[#1F2638] bg-[#0B0D14] px-3 py-2 font-mono text-xs text-slate-300">
              {work.relativePath}
            </p>
          </section>
        ) : null}

        {work.tags.length > 0 ? (
          <section className="space-y-2 border-t border-[#1F2638] pt-4">
            <h3 className="text-xs font-semibold uppercase tracking-wide text-slate-400">Tags</h3>
            <div className="flex flex-wrap gap-1.5">
              {work.tags.map((tag) => (
                <span
                  key={tag}
                  className="rounded-full border border-[#263049] bg-[#0B0D14] px-2.5 py-0.5 text-xs text-slate-300"
                >
                  {tag}
                </span>
              ))}
            </div>
          </section>
        ) : null}
      </div>
    </SlideOverDrawer>
  );
}
