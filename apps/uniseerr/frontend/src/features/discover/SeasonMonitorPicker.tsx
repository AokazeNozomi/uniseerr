import type { MediaSeason, MonitorType } from '../../core/api/types';
import { AvailabilityBadge } from '../../core/ui/Badge';

export function selectMissingSeasons(seasons: readonly MediaSeason[]): number[] {
  return seasons
    .filter(
      (season) =>
        season.seasonNumber > 0 &&
        season.availabilityStatus !== 'available' &&
        season.availabilityStatus !== 'requested' &&
        season.availabilityStatus !== 'pending',
    )
    .map((season) => season.seasonNumber);
}

export function SeasonMonitorPicker({
  seasons,
  monitorType,
  selectedSeasons,
  onMonitorTypeChange,
  onSelectedSeasonsChange,
}: {
  seasons: MediaSeason[];
  monitorType: MonitorType;
  selectedSeasons: number[];
  onMonitorTypeChange: (next: MonitorType) => void;
  onSelectedSeasonsChange: (next: number[]) => void;
}) {
  function applyMissing() {
    onMonitorTypeChange('specific_seasons');
    onSelectedSeasonsChange(selectMissingSeasons(seasons));
  }

  return (
    <div className="space-y-3 rounded-2xl border border-slate-800 bg-[#0b0f19]/80 p-4">
      <div className="flex flex-wrap items-center justify-between gap-3">
        <div className="flex items-center gap-2">
          <label htmlFor="monitor-type-select" className="text-xs font-medium text-slate-300">
            Monitor
          </label>
          <select
            id="monitor-type-select"
            value={monitorType}
            onChange={(event) => {
              const next = event.target.value as MonitorType;
              onMonitorTypeChange(next);
              if (next === 'specific_seasons' && selectedSeasons.length === 0) {
                onSelectedSeasonsChange(selectMissingSeasons(seasons));
              }
            }}
            className="rounded-xl border border-slate-700 bg-[#141c2f] px-3 py-1.5 text-xs font-medium text-white focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
          >
            <option value="all">All</option>
            <option value="future">Future only</option>
            <option value="missing_and_future">Missing &amp; future</option>
            <option value="specific_seasons">Specific seasons</option>
          </select>
        </div>

        {seasons.length > 0 ? (
          <div className="flex items-center gap-2">
            <button
              type="button"
              onClick={applyMissing}
              className="rounded-lg border border-slate-700 bg-[#141c2f] px-2.5 py-1 text-xs font-medium text-slate-200 transition hover:border-slate-500 hover:text-white"
            >
              Select missing
            </button>
            <button
              type="button"
              onClick={() => {
                onMonitorTypeChange('specific_seasons');
                onSelectedSeasonsChange(
                  seasons.filter((season) => season.seasonNumber > 0).map((season) => season.seasonNumber),
                );
              }}
              className="rounded-lg border border-slate-700 bg-[#141c2f] px-2.5 py-1 text-xs font-medium text-slate-200 transition hover:border-slate-500 hover:text-white"
            >
              Select all
            </button>
          </div>
        ) : null}
      </div>

      {seasons.length > 0 ? (
        <div className="grid gap-2 sm:grid-cols-2 lg:grid-cols-3">
          {seasons.map((season) => {
            const checked =
              monitorType === 'specific_seasons' && selectedSeasons.includes(season.seasonNumber);
            const isSpecial = season.seasonNumber === 0;
            return (
              <label
                key={season.seasonNumber}
                className={`flex cursor-pointer items-center justify-between gap-2 rounded-xl border px-3 py-2 text-xs transition ${
                  checked
                    ? 'border-sky-500/60 bg-sky-500/10 text-white'
                    : 'border-slate-800 bg-[#141c2f]/70 text-slate-300 hover:border-slate-600'
                }`}
              >
                <span className="flex min-w-0 items-center gap-2">
                  <input
                    type="checkbox"
                    checked={checked}
                    onChange={(event) => {
                      const nextChecked = event.target.checked;
                      onMonitorTypeChange('specific_seasons');
                      onSelectedSeasonsChange(
                        nextChecked
                          ? [...new Set([...selectedSeasons, season.seasonNumber])].sort(
                              (a, b) => a - b,
                            )
                          : selectedSeasons.filter((n) => n !== season.seasonNumber),
                      );
                    }}
                    className="h-3.5 w-3.5 rounded border-slate-600 bg-[#0b0f19] accent-sky-500"
                  />
                  <span className="truncate font-medium">
                    {isSpecial ? `${season.name} (opt-in)` : season.name}
                  </span>
                </span>
                <span className="flex shrink-0 items-center gap-1.5">
                  <span className="text-[11px] text-slate-400">{season.episodeCount} ep</span>
                  <AvailabilityBadge status={season.availabilityStatus} />
                </span>
              </label>
            );
          })}
        </div>
      ) : null}
    </div>
  );
}
