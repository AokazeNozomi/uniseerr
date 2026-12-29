import { ChevronLeft, ChevronRight, Settings, ShieldAlert, ShieldCheck } from 'lucide-react';
import type { ReactNode } from 'react';
import type { ArrExtensionBundle } from './api';
import { normalizeVersion } from './http';
import { Badge, type BadgeTone } from './ui';

export function trustBadge(bundle: Pick<ArrExtensionBundle, 'trustStatus' | 'installed'>): {
  label: string;
  tone: BadgeTone;
} {
  switch (bundle.trustStatus) {
    case 'approved':
      return { label: 'Approved', tone: 'emerald' };
    case 'pending_approval':
      return { label: 'Pending Approval', tone: 'amber' };
    case 'digest_changed':
      return { label: 'Digest Changed', tone: 'rose' };
    case 'disabled':
      return { label: 'Disabled', tone: 'neutral' };
    default:
      return { label: 'Pending Approval', tone: 'amber' };
  }
}

export function bundleNeedsActionableReview(bundle: ArrExtensionBundle): boolean {
  return (
    bundle.trustStatus === 'digest_changed' ||
    (bundle.installed && bundle.trustStatus === 'pending_approval')
  );
}

function contentRatingTone(contentRating: string): BadgeTone {
  const normalized = contentRating.trim().toLowerCase();
  if (normalized === 'safe') return 'sky';
  if (normalized === 'nsfw' || normalized === 'adult') return 'rose';
  return 'amber';
}

function formatLanguageSummary(languages: readonly string[]): string {
  if (languages.length <= 3) {
    return languages.join(', ');
  }
  return `${languages.slice(0, 3).join(', ')} +${languages.length - 3}`;
}

export interface ExtensionsTableProps {
  totalExtensions: number;
  filteredCount: number;
  pageItems: readonly ArrExtensionBundle[];
  startIndex: number;
  currentPage: number;
  totalPages: number;
  emptyBundlesMessage: ReactNode;
  isBusy: (id: string) => boolean;
  onInstall: (bundle: ArrExtensionBundle) => void;
  onReview: (bundle: ArrExtensionBundle) => void;
  onSettings: (bundle: ArrExtensionBundle) => void;
  onDisable: (bundle: ArrExtensionBundle) => void;
  onPreviousPage: () => void;
  onNextPage: () => void;
}

export function ExtensionsTable({
  totalExtensions,
  filteredCount,
  pageItems,
  startIndex,
  currentPage,
  totalPages,
  emptyBundlesMessage,
  isBusy,
  onInstall,
  onReview,
  onSettings,
  onDisable,
  onPreviousPage,
  onNextPage,
}: ExtensionsTableProps) {
  if (totalExtensions === 0) {
    return (
      <p className="px-4 py-10 text-center text-xs text-slate-500">{emptyBundlesMessage}</p>
    );
  }
  if (filteredCount === 0) {
    return (
      <p className="px-4 py-10 text-center text-xs text-slate-500">
        No extension bundles match your current filter.
      </p>
    );
  }

  return (
    <>
      <div className="overflow-x-auto">
        <table className="w-full text-left text-sm">
          <thead className="border-b border-[#1F2638] text-[11px] uppercase tracking-wide text-slate-500">
            <tr>
              <th className="px-4 py-2 font-medium">Name</th>
              <th className="px-3 py-2 font-medium">Ver</th>
              <th className="px-3 py-2 font-medium">Langs</th>
              <th className="px-3 py-2 font-medium">Rating</th>
              <th className="px-4 py-2 text-right font-medium">Actions</th>
            </tr>
          </thead>
          <tbody className="divide-y divide-[#1A2030]">
            {pageItems.map((bundle) => {
              const badge = trustBadge(bundle);
              const needsReview =
                bundle.trustStatus === 'pending_approval' ||
                bundle.trustStatus === 'digest_changed';
              const trimmedSha = bundle.sha256.trim();
              const showReviewButton =
                needsReview && (bundle.installed || trimmedSha.length > 0);
              const showStatusBadge =
                bundle.installed ||
                bundle.trustStatus === 'digest_changed' ||
                bundle.trustStatus === 'disabled';
              const showSettingsButton =
                bundle.installed || Object.keys(bundle.settings ?? {}).length > 0;
              const busy = isBusy(bundle.id);

              return (
                <tr key={bundle.id} className="hover:bg-[#151B2A]">
                  <td className="px-4 py-2.5">
                    <div className="flex flex-wrap items-center gap-2">
                      <span className="font-medium text-white">{bundle.name}</span>
                      {showStatusBadge ? (
                        <Badge tone={badge.tone}>
                          {bundleNeedsActionableReview(bundle) ? (
                            <ShieldAlert className="h-3 w-3" />
                          ) : bundle.trustStatus === 'approved' ? (
                            <ShieldCheck className="h-3 w-3" />
                          ) : null}
                          {badge.label}
                        </Badge>
                      ) : null}
                    </div>
                  </td>
                  <td className="px-3 py-2.5 font-mono text-xs text-slate-300 tabular-nums">
                    v{normalizeVersion(bundle.version)}
                  </td>
                  <td
                    className="px-3 py-2.5 text-xs text-slate-400"
                    title={bundle.languages?.join(', ')}
                  >
                    {bundle.languages && bundle.languages.length > 0
                      ? formatLanguageSummary(bundle.languages)
                      : '—'}
                  </td>
                  <td className="px-3 py-2.5">
                    {bundle.contentRating ? (
                      <Badge tone={contentRatingTone(bundle.contentRating)}>
                        {bundle.contentRating}
                      </Badge>
                    ) : (
                      <span className="text-xs text-slate-500">—</span>
                    )}
                  </td>
                  <td className="px-4 py-2.5">
                    <div className="flex flex-wrap items-center justify-end gap-1.5">
                      {!bundle.installed ? (
                        <button
                          type="button"
                          disabled={busy}
                          onClick={() => onInstall(bundle)}
                          className="rounded-lg bg-[var(--arr-accent-btn-bg)] px-2.5 py-1 text-xs font-semibold text-[var(--arr-accent-btn-fg)] transition hover:bg-[var(--arr-accent-btn-hover)] disabled:opacity-50"
                        >
                          Install
                        </button>
                      ) : null}

                      {showReviewButton ? (
                        <button
                          type="button"
                          onClick={() => onReview(bundle)}
                          className="rounded-lg bg-amber-500 px-2.5 py-1 text-xs font-semibold text-slate-950 transition hover:bg-amber-400"
                        >
                          Review Trust Gate
                        </button>
                      ) : null}

                      {bundle.trustStatus === 'approved' || bundle.trustStatus === 'disabled' ? (
                        <button
                          type="button"
                          onClick={() => onReview(bundle)}
                          className="rounded-lg border border-[#263049] bg-[#141926] px-2.5 py-1 text-xs font-medium text-slate-200 transition hover:bg-[#1C2336]"
                        >
                          Inspect
                        </button>
                      ) : null}

                      {showSettingsButton ? (
                        <button
                          type="button"
                          onClick={() => onSettings(bundle)}
                          aria-label={`Settings for ${bundle.name}`}
                          className="inline-flex items-center gap-1 rounded-lg border border-[#263049] bg-[#141926] px-2.5 py-1 text-xs font-medium text-slate-200 transition hover:bg-[#1C2336]"
                        >
                          <Settings className="h-3.5 w-3.5" />
                          Settings
                        </button>
                      ) : null}

                      {bundle.enabled && bundle.trustStatus !== 'disabled' ? (
                        <button
                          type="button"
                          disabled={busy}
                          onClick={() => onDisable(bundle)}
                          className="rounded-lg border border-rose-500/35 bg-rose-500/10 px-2.5 py-1 text-xs font-medium text-rose-200 transition hover:bg-rose-500/20 disabled:opacity-50"
                        >
                          Disable
                        </button>
                      ) : null}
                    </div>
                  </td>
                </tr>
              );
            })}
          </tbody>
        </table>
      </div>

      <div className="flex flex-wrap items-center justify-between gap-3 border-t border-[#1F2638] px-4 py-3 text-xs text-slate-400">
        <span className="tabular-nums">
          Showing {startIndex + 1}–{Math.min(startIndex + pageItems.length, filteredCount)} of{' '}
          {filteredCount}
        </span>

        {totalPages > 1 ? (
          <div className="flex items-center gap-2">
            <button
              type="button"
              disabled={currentPage <= 1}
              onClick={onPreviousPage}
              className="inline-flex items-center gap-1 rounded-lg border border-[#263049] bg-[#141926] px-2.5 py-1 font-medium text-slate-200 transition hover:bg-[#1C2336] disabled:opacity-40"
            >
              <ChevronLeft className="h-3.5 w-3.5" />
              Previous
            </button>
            <span className="tabular-nums">
              Page {currentPage} of {totalPages}
            </span>
            <button
              type="button"
              disabled={currentPage >= totalPages}
              onClick={onNextPage}
              className="inline-flex items-center gap-1 rounded-lg border border-[#263049] bg-[#141926] px-2.5 py-1 font-medium text-slate-200 transition hover:bg-[#1C2336] disabled:opacity-40"
            >
              Next
              <ChevronRight className="h-3.5 w-3.5" />
            </button>
          </div>
        ) : null}
      </div>
    </>
  );
}
