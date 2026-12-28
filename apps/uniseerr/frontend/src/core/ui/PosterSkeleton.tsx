export function PosterSkeleton({
  aspect = 'poster',
  className = '',
}: {
  aspect?: 'poster' | 'square';
  className?: string;
}) {
  return (
    <div
      aria-hidden="true"
      className={`animate-pulse space-y-2 ${className}`}
    >
      <div
        className={`w-full rounded-xl bg-slate-800/80 ${
          aspect === 'square' ? 'aspect-square' : 'aspect-[2/3]'
        }`}
      />
      <div className="h-3.5 w-4/5 rounded bg-slate-800/70" />
      <div className="h-3 w-1/3 rounded bg-slate-800/50" />
    </div>
  );
}

export function PosterRailSkeleton({ count = 6 }: { count?: number }) {
  return (
    <section className="space-y-3" aria-busy="true" aria-label="Loading discovery rail">
      <div className="h-5 w-44 animate-pulse rounded bg-slate-800/80" />
      <div className="flex gap-4 overflow-hidden">
        {Array.from({ length: count }, (_, index) => (
          <PosterSkeleton key={index} className="w-36 shrink-0 sm:w-40 md:w-44" />
        ))}
      </div>
    </section>
  );
}
