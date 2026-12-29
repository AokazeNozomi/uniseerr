import { BookOpen, Film, Headphones, Sparkles, Tv } from 'lucide-react';
import { useState } from 'react';
import { Link } from 'react-router-dom';
import {
  mediaDomainLabel,
  safeCoverUrl,
  type AvailabilityStatus,
  type MediaDomain,
  type MediaItem,
} from '../api/types';

const STATUS_DOT_META: Record<
  Exclude<AvailabilityStatus, 'none'>,
  { className: string; label: string }
> = {
  available: { className: 'bg-emerald-400 shadow-emerald-950/80', label: 'Available' },
  partially_available: { className: 'bg-amber-400 shadow-amber-950/80', label: 'Partial' },
  requested: { className: 'bg-sky-400 shadow-sky-950/80', label: 'Requested' },
  pending: { className: 'bg-amber-400 shadow-amber-950/80', label: 'Pending' },
  blocklisted: { className: 'bg-rose-500 shadow-rose-950/80', label: 'Blocklisted' },
};

function DomainFallbackIcon({ mediaType }: { mediaType: MediaDomain }) {
  switch (mediaType) {
    case 'movie':
      return <Film className="h-8 w-8 text-slate-500" aria-hidden="true" />;
    case 'tv':
      return <Tv className="h-8 w-8 text-slate-500" aria-hidden="true" />;
    case 'anime':
      return <Sparkles className="h-8 w-8 text-slate-500" aria-hidden="true" />;
    case 'manga':
      return <BookOpen className="h-8 w-8 text-slate-500" aria-hidden="true" />;
    case 'audio':
      return <Headphones className="h-8 w-8 text-slate-500" aria-hidden="true" />;
  }
}

export function MediaCard({
  item,
  effectiveAllowAdult,
  showSourceLabel = false,
  showDomainLabel = false,
  className = '',
  onSelect,
}: {
  item: MediaItem;
  effectiveAllowAdult: boolean;
  showSourceLabel?: boolean;
  showDomainLabel?: boolean;
  className?: string;
  onSelect?: (item: MediaItem) => void;
}) {
  const [imageFailed, setImageFailed] = useState(false);
  const coverSrc = safeCoverUrl(item);
  const showAdultBadge = effectiveAllowAdult && item.isAdult === true;
  const statusDot =
    item.availabilityStatus && item.availabilityStatus !== 'none'
      ? STATUS_DOT_META[item.availabilityStatus]
      : null;
  const isAudio = item.mediaType === 'audio';
  const detailPath = `/media/${encodeURIComponent(item.mediaType)}/${encodeURIComponent(item.providerId)}/${encodeURIComponent(item.externalId)}`;

  const cardBody = (
    <>
      <div className="relative aspect-[2/3] w-full overflow-hidden rounded-xl border border-slate-800/90 bg-[#141c2f] transition duration-200 group-hover:border-sky-400/60 group-hover:shadow-lg group-hover:shadow-sky-950/40">
        {!imageFailed ? (
          isAudio ? (
            <>
              <img
                src={coverSrc}
                alt=""
                aria-hidden="true"
                loading="lazy"
                className="h-full w-full scale-110 object-cover opacity-55 blur-xl"
              />
              <div className="absolute inset-0 bg-[#0b0f19]/45" />
              <div className="absolute inset-0 flex items-center justify-center p-3">
                <img
                  src={coverSrc}
                  alt={item.title}
                  loading="lazy"
                  onError={() => setImageFailed(true)}
                  className="aspect-square w-full rounded-lg object-cover shadow-xl transition duration-300 group-hover:scale-[1.03]"
                />
              </div>
            </>
          ) : (
            <img
              src={coverSrc}
              alt={item.title}
              loading="lazy"
              onError={() => setImageFailed(true)}
              className="h-full w-full object-cover transition duration-300 group-hover:scale-[1.03]"
            />
          )
        ) : (
          <div className="flex h-full w-full flex-col items-center justify-center gap-2 bg-gradient-to-br from-slate-800/90 via-[#141c2f] to-[#0b0f19] p-4 text-center">
            <DomainFallbackIcon mediaType={item.mediaType} />
            <span className="line-clamp-3 text-xs font-medium text-slate-400">{item.title}</span>
          </div>
        )}

        {statusDot ? (
          <span
            title={statusDot.label}
            aria-label={statusDot.label}
            className={`absolute top-2.5 right-2.5 h-3 w-3 rounded-full border border-[#0b0f19]/80 shadow-md ${statusDot.className}`}
          />
        ) : null}

        {showAdultBadge ? (
          <span className="absolute bottom-2 left-2 rounded-md border border-rose-400/40 bg-rose-950/85 px-1.5 py-0.5 text-[10px] font-bold tracking-wide text-rose-100 backdrop-blur-sm">
            18+
          </span>
        ) : null}
      </div>

      <div className="mt-2 min-w-0 space-y-0.5 px-0.5">
        <p className="line-clamp-2 text-sm leading-snug font-medium text-slate-100 transition group-hover:text-white">
          {item.title}
        </p>
        {item.year || showDomainLabel || showSourceLabel ? (
          <div className="flex flex-wrap items-center gap-x-2 gap-y-0.5 text-xs text-slate-400">
            {item.year ? <span>{item.year}</span> : null}
            {showDomainLabel ? <span>{mediaDomainLabel(item.mediaType)}</span> : null}
            {showSourceLabel && item.providerId ? (
              <span className="truncate uppercase tracking-wide text-slate-500">
                {item.providerId}
              </span>
            ) : null}
          </div>
        ) : null}
      </div>
    </>
  );

  const wrapperClasses = `group flex flex-col text-left focus:outline-none focus-visible:ring-2 focus-visible:ring-sky-400 focus-visible:ring-offset-2 focus-visible:ring-offset-[#0b0f19] rounded-xl ${className}`;

  if (onSelect) {
    return (
      <button type="button" onClick={() => onSelect(item)} className={wrapperClasses}>
        {cardBody}
      </button>
    );
  }

  return (
    <Link to={detailPath} state={{ item }} className={wrapperClasses}>
      {cardBody}
    </Link>
  );
}
