import { BookOpen, Languages, Music, Sparkles, Subtitles } from 'lucide-react';
import { Badge, ErrorBanner, SlideOverDrawer, type BadgeTone } from '@uniseerr/arr-ui';
import { isSafeHttpOrRelativeUrl } from '../api/client';
import type { KeigoSubStatus, LibraryWork } from '../api/types';

export function workKey(work: Pick<LibraryWork, 'providerId' | 'id'>): string {
  return `${work.providerId}:${work.id}`;
}

export function formatLrcLabel(mode: LibraryWork['lrcMode']): string {
  if (mode === 'bilingual') return 'Bilingual';
  if (mode === 'en-only') return 'EN';
  if (mode === 'ja') return 'JA';
  return '—';
}

export function SubtitleStatusIndicator({
  status,
  error,
}: {
  status: KeigoSubStatus;
  error?: string | null;
}) {
  if (status === 'unavailable' || status === 'none') {
    const tooltip =
      status === 'unavailable'
        ? 'Subtitle service offline or unconfigured'
        : 'Subtitles not generated';
    return (
      <span className="text-xs text-slate-500" title={tooltip} aria-label={tooltip}>
        —
      </span>
    );
  }
  const map: Record<
    Exclude<KeigoSubStatus, 'unavailable' | 'none'>,
    { label: string; tone: BadgeTone }
  > = {
    ready: { label: 'Ready', tone: 'emerald' },
    queued: { label: 'Queued', tone: 'amber' },
    processing: { label: 'Processing', tone: 'sky' },
    error: { label: 'Error', tone: 'rose' },
  };
  const info = map[status];
  return (
    <Badge tone={info.tone} title={error ?? undefined}>
      {status === 'ready' ? <Sparkles className="h-3 w-3" /> : null}
      {info.label}
    </Badge>
  );
}

export function WorkCover({
  work,
  failed,
  onError,
  className,
  iconClassName = 'h-5 w-5',
}: {
  work: LibraryWork;
  failed: boolean;
  onError: (key: string) => void;
  className: string;
  iconClassName?: string;
}) {
  const safeUrl = !failed && isSafeHttpOrRelativeUrl(work.coverUrl) ? work.coverUrl : null;
  if (safeUrl) {
    return (
      <img
        src={safeUrl}
        alt={work.title}
        loading="lazy"
        onError={() => onError(workKey(work))}
        className={`shrink-0 object-cover ${className}`}
      />
    );
  }
  return (
    <div
      aria-label={`${work.title} audio placeholder`}
      className={`flex shrink-0 items-center justify-center bg-[#0B0D14] text-amber-400/65 ring-1 ring-[#232B40] ${className}`}
    >
      <Music className={iconClassName} />
    </div>
  );
}

export interface LibraryWorkDrawerProps {
  work: LibraryWork;
  busy: boolean;
  coverFailed: boolean;
  onCoverError: (key: string) => void;
  onGenerateSubtitles: (work: LibraryWork) => void;
  onToggleLrcMode: (work: LibraryWork) => void;
  onOpenExtras: (work: LibraryWork) => void;
  onClose: () => void;
}

export function LibraryWorkDrawer({
  work,
  busy,
  coverFailed,
  onCoverError,
  onGenerateSubtitles,
  onToggleLrcMode,
  onOpenExtras,
  onClose,
}: LibraryWorkDrawerProps) {
  return (
    <SlideOverDrawer title={work.title} subtitle={work.circle ?? undefined} onClose={onClose}>
      <div className="space-y-5">
        <div className="aspect-[4/3] w-full overflow-hidden rounded-xl border border-[#1F2638] bg-[#0B0D14]">
          <WorkCover
            work={work}
            failed={coverFailed}
            onError={onCoverError}
            className="h-full w-full"
            iconClassName="h-10 w-10"
          />
        </div>

        <div className="flex flex-wrap items-center gap-1.5">
          {work.workCode ? <Badge tone="amber">{work.workCode}</Badge> : null}
          {work.format ? <Badge>{work.format.toUpperCase()}</Badge> : null}
          {work.isAdult ? <Badge tone="rose">18+</Badge> : null}
          <SubtitleStatusIndicator status={work.keigoSubStatus} error={work.keigoSubError} />
        </div>

        {work.keigoSubError ? <ErrorBanner message={work.keigoSubError} /> : null}

        <div className="flex flex-wrap gap-2">
          <button
            type="button"
            disabled={busy}
            onClick={() => onGenerateSubtitles(work)}
            className="inline-flex items-center gap-1.5 rounded-lg bg-[var(--arr-accent-btn-bg)] px-3 py-2 text-xs font-semibold text-[var(--arr-accent-btn-fg)] transition hover:bg-[var(--arr-accent-btn-hover)] disabled:opacity-50"
          >
            <Subtitles className="h-3.5 w-3.5" />
            Generate Subtitles
          </button>
          <button
            type="button"
            disabled={busy}
            onClick={() => onToggleLrcMode(work)}
            className="inline-flex items-center gap-1.5 rounded-lg border border-[#2A3550] bg-[#161C2B] px-3 py-2 text-xs font-medium text-slate-200 transition hover:bg-[#1E263A] disabled:opacity-50"
          >
            <Languages className="h-3.5 w-3.5" />
            {work.lrcMode === 'bilingual' ? 'Switch to EN LRC' : 'Switch to Bilingual LRC'}
          </button>
          <button
            type="button"
            onClick={() => onOpenExtras(work)}
            className="inline-flex items-center gap-1.5 rounded-lg border border-[#2A3550] bg-[#161C2B] px-3 py-2 text-xs font-medium text-slate-200 transition hover:bg-[#1E263A]"
          >
            <BookOpen className="h-3.5 w-3.5" />
            Extras ({work.extrasCount})
          </button>
        </div>

        <dl className="grid grid-cols-2 gap-3 rounded-lg border border-[#1F2638] bg-[#0B0D14] p-3.5 text-xs">
          <div>
            <dt className="text-slate-500">Tracks</dt>
            <dd className="mt-0.5 font-medium text-slate-100 tabular-nums">{work.trackCount}</dd>
          </div>
          <div>
            <dt className="text-slate-500">Scripts</dt>
            <dd className="mt-0.5 font-medium text-slate-100">
              {work.hasScripts ? 'Available' : 'None'}
            </dd>
          </div>
          <div>
            <dt className="text-slate-500">Extras</dt>
            <dd className="mt-0.5 font-medium text-slate-100 tabular-nums">{work.extrasCount}</dd>
          </div>
          <div>
            <dt className="text-slate-500">LRC Mode</dt>
            <dd className="mt-0.5 font-medium text-slate-100">{formatLrcLabel(work.lrcMode)}</dd>
          </div>
        </dl>

        {work.voiceActors && work.voiceActors.length > 0 ? (
          <div>
            <h3 className="text-xs font-semibold uppercase tracking-wide text-slate-500">
              Voice Actors
            </h3>
            <div className="mt-2 flex flex-wrap gap-1.5">
              {work.voiceActors.map((actor) => (
                <Badge key={actor} tone="sky">
                  {actor}
                </Badge>
              ))}
            </div>
          </div>
        ) : null}

        {work.tags.length > 0 ? (
          <div>
            <h3 className="text-xs font-semibold uppercase tracking-wide text-slate-500">Tags</h3>
            <div className="mt-2 flex flex-wrap gap-1.5">
              {work.tags.map((tag) => (
                <Badge key={tag}>{tag}</Badge>
              ))}
            </div>
          </div>
        ) : null}

        <div>
          <h3 className="text-xs font-semibold uppercase tracking-wide text-slate-500">
            Canonical IDs
          </h3>
          <dl className="mt-2 space-y-1.5 rounded-lg border border-[#1F2638] bg-[#0B0D14] p-3 font-mono text-xs">
            <div className="flex justify-between gap-3">
              <dt className="text-slate-500">provider</dt>
              <dd className="truncate text-slate-200">{work.providerId}</dd>
            </div>
            <div className="flex justify-between gap-3">
              <dt className="text-slate-500">externalId</dt>
              <dd className="truncate text-slate-200">{work.id}</dd>
            </div>
            {Object.entries(work.canonicalIds ?? {}).map(([idKey, idValue]) => (
              <div key={idKey} className="flex justify-between gap-3">
                <dt className="text-slate-500">{idKey}</dt>
                <dd className="truncate text-slate-200">{idValue}</dd>
              </div>
            ))}
          </dl>
        </div>
      </div>
    </SlideOverDrawer>
  );
}
