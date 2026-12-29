import { ImageLightbox } from '@uniseerr/arr-ui/primitives';
import { Maximize2 } from 'lucide-react';
import { useState, type ReactNode } from 'react';
import { mediaDomainLabel, safeCoverUrl, type MediaDetail } from '../../core/api/types';
import { AvailabilityBadge, Badge } from '../../core/ui/Badge';
import { DomainIcon } from '../../core/ui/DomainIcon';

export function MediaHeroHeader({
  detail,
  effectiveAllowAdult,
  isBlocklisted,
  children,
}: {
  detail: MediaDetail;
  effectiveAllowAdult: boolean;
  isBlocklisted: boolean;
  children: ReactNode;
}) {
  const [coverFailed, setCoverFailed] = useState(false);
  const [lightboxOpen, setLightboxOpen] = useState(false);
  const coverSrc = safeCoverUrl(detail);
  const isAudio = detail.mediaType === 'audio';
  const showAdultBadge = effectiveAllowAdult && detail.isAdult === true;

  return (
    <>
      <section className="relative overflow-hidden rounded-3xl border border-slate-800/90 bg-[#0f1524] shadow-2xl">
        {!coverFailed ? (
          <>
            <img
              src={coverSrc}
              alt=""
              aria-hidden="true"
              className="pointer-events-none absolute inset-0 h-full w-full scale-110 object-cover opacity-25 blur-3xl"
            />
            <div className="pointer-events-none absolute inset-0 bg-gradient-to-t from-[#0b0f19] via-[#0b0f19]/80 to-[#0b0f19]/45" />
          </>
        ) : null}

        <div className="relative grid gap-6 p-5 sm:p-8 md:grid-cols-[240px_1fr] md:gap-8">
          <button
            type="button"
            disabled={coverFailed}
            onClick={() => setLightboxOpen(true)}
            aria-label={`Preview artwork for ${detail.title}`}
            className="group relative mx-auto w-48 overflow-hidden rounded-2xl border border-slate-700/70 bg-[#141c2f] shadow-2xl focus:outline-none focus-visible:ring-2 focus-visible:ring-sky-400 disabled:cursor-default sm:w-56 md:mx-0 md:w-full"
          >
            {!coverFailed ? (
              isAudio ? (
                <div className="relative aspect-[2/3] w-full overflow-hidden">
                  <img
                    src={coverSrc}
                    alt=""
                    aria-hidden="true"
                    className="h-full w-full scale-110 object-cover opacity-55 blur-xl"
                  />
                  <div className="absolute inset-0 bg-[#0b0f19]/45" />
                  <div className="absolute inset-0 flex items-center justify-center p-4">
                    <img
                      src={coverSrc}
                      alt={detail.title}
                      onError={() => setCoverFailed(true)}
                      className="aspect-square w-full rounded-xl object-cover shadow-2xl"
                    />
                  </div>
                </div>
              ) : (
                <img
                  src={coverSrc}
                  alt={detail.title}
                  onError={() => setCoverFailed(true)}
                  className="aspect-[2/3] w-full object-cover"
                />
              )
            ) : (
              <div className="flex aspect-[2/3] w-full flex-col items-center justify-center gap-3 bg-gradient-to-br from-slate-800/80 to-[#0b0f19] p-6">
                <DomainIcon mediaType={detail.mediaType} className="h-10 w-10 text-slate-500" />
              </div>
            )}

            {!coverFailed ? (
              <span className="pointer-events-none absolute right-2.5 bottom-2.5 rounded-lg bg-slate-950/75 p-1.5 text-slate-200 opacity-0 backdrop-blur transition group-hover:opacity-100">
                <Maximize2 className="h-3.5 w-3.5" aria-hidden="true" />
              </span>
            ) : null}
          </button>

          <div className="flex min-w-0 flex-col justify-between gap-6">
            <div className="space-y-4">
              <div className="space-y-1.5">
                <h1 className="text-3xl font-bold tracking-tight text-white sm:text-4xl">
                  {detail.title}
                </h1>
                {detail.subtitle ? <p className="text-sm text-slate-300">{detail.subtitle}</p> : null}
              </div>

              <div className="flex flex-wrap items-center gap-2">
                <Badge tone="neutral">{mediaDomainLabel(detail.mediaType)}</Badge>
                {detail.year ? <Badge tone="neutral">{detail.year}</Badge> : null}
                {detail.durationMinutes ? (
                  <Badge tone="neutral">{detail.durationMinutes} min</Badge>
                ) : null}
                {detail.pageCount ? <Badge tone="neutral">{detail.pageCount} pages</Badge> : null}
                {typeof detail.rating === 'number' ? (
                  <Badge tone="sky">{detail.rating.toFixed(1)}</Badge>
                ) : null}
                {showAdultBadge ? <Badge tone="rose">18+</Badge> : null}
                <AvailabilityBadge status={detail.availabilityStatus} />
                {isBlocklisted && detail.availabilityStatus !== 'blocklisted' ? (
                  <Badge tone="rose">Blocklisted</Badge>
                ) : null}
              </div>

              {detail.creator ? (
                <p className="text-sm text-slate-300">
                  <span className="text-slate-400">By</span>{' '}
                  <span className="font-medium text-white">{detail.creator}</span>
                </p>
              ) : null}

              <p className="max-w-3xl text-sm leading-relaxed text-slate-200 sm:text-base">
                {detail.overview || 'No synopsis available for this title.'}
              </p>

              {detail.genres && detail.genres.length > 0 ? (
                <div className="flex flex-wrap gap-1.5">
                  {detail.genres.map((genre) => (
                    <span
                      key={genre}
                      className="rounded-lg border border-slate-700/70 bg-slate-900/60 px-2.5 py-0.5 text-xs text-slate-300"
                    >
                      {genre}
                    </span>
                  ))}
                </div>
              ) : null}
            </div>

            {children}
          </div>
        </div>
      </section>

      <ImageLightbox
        open={lightboxOpen && !coverFailed}
        src={coverSrc}
        alt={detail.title}
        onClose={() => setLightboxOpen(false)}
      />
    </>
  );
}
