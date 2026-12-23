import { mediaDomainLabel, safeCoverUrl, type MediaItem } from '../api/types';
import { AvailabilityBadge, Badge } from './Badge';

export function MediaCard({
  item,
  effectiveAllowAdult,
  onSelect,
}: {
  item: MediaItem;
  effectiveAllowAdult: boolean;
  onSelect: (item: MediaItem) => void;
}) {
  const showAdultBadge = effectiveAllowAdult && item.isAdult === true;

  return (
    <button
      type="button"
      onClick={() => onSelect(item)}
      className="group relative flex flex-col overflow-hidden rounded-xl border border-slate-800/90 bg-[#141c2f] text-left transition duration-200 hover:-translate-y-0.5 hover:border-indigo-500/60 hover:shadow-xl hover:shadow-indigo-950/40 focus:outline-none focus-visible:ring-2 focus-visible:ring-indigo-400"
    >
      <div className="relative aspect-[2/3] w-full overflow-hidden bg-slate-900">
        <img
          src={safeCoverUrl(item)}
          alt={item.title}
          loading="lazy"
          className="h-full w-full object-cover transition duration-300 group-hover:scale-105"
          onError={(event) => {
            event.currentTarget.style.opacity = '0';
          }}
        />
        <div className="absolute inset-0 bg-gradient-to-t from-[#0b0f19] via-transparent to-black/30" />

        <div className="absolute top-2 left-2 flex flex-wrap gap-1">
          <Badge tone="neutral">{mediaDomainLabel(item.mediaType)}</Badge>
          {showAdultBadge ? <Badge tone="rose">18+</Badge> : null}
        </div>

        <div className="absolute top-2 right-2">
          <AvailabilityBadge status={item.availabilityStatus} />
        </div>

        <div className="absolute right-0 bottom-0 left-0 p-3">
          <p className="line-clamp-2 text-sm font-semibold text-white">{item.title}</p>
          <div className="mt-0.5 flex items-center gap-2 text-xs text-slate-300">
            {item.year ? <span>{item.year}</span> : null}
            {item.providerId ? <span className="truncate uppercase text-slate-400">{item.providerId}</span> : null}
          </div>
        </div>
      </div>
    </button>
  );
}
