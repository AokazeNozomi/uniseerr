import { ToggleSwitch } from '@uniseerr/arr-ui/primitives';
import {
  ChevronLeft,
  ChevronRight,
  Download,
  Settings,
  ShieldAlert,
  ShieldCheck,
  Trash2,
} from 'lucide-react';
import type { AvailableRepoEntry, InstalledExtension } from '../../core/api/types';
import { Badge } from '../../core/ui/Badge';
import { formatLanguages, formatVersion, ratingTone } from './extensionFormatters';
import type { TrustInspectionTarget } from './ExtensionTrustModal';

export type ExtensionRow =
  | {
      kind: 'installed';
      key: string;
      extension: InstalledExtension;
      updateEntry?: AvailableRepoEntry;
    }
  | {
      kind: 'available';
      key: string;
      entry: AvailableRepoEntry;
    };

function hasConfigurableSettings(extension: InstalledExtension): boolean {
  return (
    extension.settingsSchema.length > 0 ||
    (Boolean(extension.jpProxyPolicy) && extension.jpProxyPolicy !== 'never') ||
    Boolean(extension.authLogin) ||
    Boolean(extension.proxyConfigured)
  );
}

export function ExtensionsTable({
  rows,
  totalCount,
  page,
  totalPages,
  pageSize,
  installPending,
  togglePending,
  onPageChange,
  onInspect,
  onInstall,
  onToggleDiscover,
  onOpenSettings,
  onRemove,
}: {
  rows: ExtensionRow[];
  totalCount: number;
  page: number;
  totalPages: number;
  pageSize: number;
  installPending: boolean;
  togglePending: boolean;
  onPageChange: (nextPage: number) => void;
  onInspect: (target: TrustInspectionTarget) => void;
  onInstall: (entry: AvailableRepoEntry) => void;
  onToggleDiscover: (extension: InstalledExtension, nextChecked: boolean) => void;
  onOpenSettings: (extension: InstalledExtension) => void;
  onRemove: (extension: InstalledExtension) => void;
}) {
  const startIndex = (page - 1) * pageSize;
  const rangeStart = totalCount === 0 ? 0 : startIndex + 1;
  const rangeEnd = Math.min(startIndex + pageSize, totalCount);

  return (
    <div className="overflow-hidden rounded-2xl border border-slate-800/90 bg-[#141c2f]">
      <div className="overflow-x-auto">
        <table className="w-full min-w-[680px] border-collapse text-left text-sm">
          <thead>
            <tr className="border-b border-slate-800 bg-[#0f1524] text-[11px] font-semibold uppercase tracking-wider text-slate-400">
              <th className="px-4 py-3">Name</th>
              <th className="px-3 py-3">Ver</th>
              <th className="px-3 py-3">Langs</th>
              <th className="px-3 py-3">Rating</th>
              <th className="px-3 py-3 text-center">Discover</th>
              <th className="px-4 py-3 text-right">Actions</th>
            </tr>
          </thead>
          <tbody className="divide-y divide-slate-800/80">
            {rows.map((row) => {
              if (row.kind === 'available') {
                const { entry } = row;
                return (
                  <tr key={row.key} className="transition hover:bg-slate-800/35">
                    <td className="px-4 py-3">
                      <div className="font-medium text-white">{entry.name}</div>
                    </td>
                    <td className="px-3 py-3 font-mono text-xs text-slate-300">
                      {formatVersion(entry.version)}
                    </td>
                    <td className="px-3 py-3 text-xs text-slate-300">
                      {formatLanguages(entry.languages)}
                    </td>
                    <td className="px-3 py-3">
                      <Badge tone={ratingTone(entry.contentRating)}>{entry.contentRating}</Badge>
                    </td>
                    <td className="px-3 py-3 text-center text-xs text-slate-600">—</td>
                    <td className="px-4 py-3">
                      <div className="flex items-center justify-end gap-2">
                        <button
                          type="button"
                          onClick={() => onInspect({ kind: 'available', entry })}
                          aria-label={`Inspect ${entry.name}`}
                          className="rounded-lg border border-slate-700 bg-[#0b0f19] p-1.5 text-slate-300 transition hover:border-slate-500 hover:text-white"
                        >
                          <ShieldCheck className="h-4 w-4" aria-hidden="true" />
                        </button>
                        <button
                          type="button"
                          disabled={installPending}
                          onClick={() => onInstall(entry)}
                          className="inline-flex items-center gap-1.5 rounded-lg bg-sky-600 px-3 py-1.5 text-xs font-semibold text-white transition hover:bg-sky-500 disabled:opacity-50"
                        >
                          <Download className="h-3.5 w-3.5" aria-hidden="true" />
                          Install
                        </button>
                      </div>
                    </td>
                  </tr>
                );
              }

              const { extension, updateEntry } = row;
              const isPending = extension.status === 'pending_approval';
              const isApproved = extension.status === 'approved' && extension.enabled;

              return (
                <tr key={row.key} className="transition hover:bg-slate-800/35">
                  <td className="px-4 py-3">
                    <div className="flex flex-wrap items-center gap-2">
                      <span className="font-medium text-white">{extension.name}</span>
                      {extension.isBuiltin ? <Badge tone="neutral">Built-in</Badge> : null}
                      {isPending ? <Badge tone="amber">Needs Review</Badge> : null}
                      {!isPending && !extension.enabled ? (
                        <Badge tone="neutral">Disabled</Badge>
                      ) : null}
                      {extension.lastError ? <Badge tone="rose">Error</Badge> : null}
                    </div>
                  </td>
                  <td className="px-3 py-3 font-mono text-xs text-slate-300">
                    {formatVersion(extension.version)}
                  </td>
                  <td className="px-3 py-3 text-xs text-slate-300">
                    {formatLanguages(extension.languages)}
                  </td>
                  <td className="px-3 py-3">
                    <Badge tone={ratingTone(extension.contentRating)}>
                      {extension.contentRating}
                    </Badge>
                  </td>
                  <td className="px-3 py-3">
                    <div className="flex justify-center">
                      {isApproved ? (
                        <ToggleSwitch
                          size="sm"
                          checked={extension.showInDiscover}
                          disabled={togglePending}
                          label={`Show ${extension.name} in Discover`}
                          onChange={(nextChecked) => onToggleDiscover(extension, nextChecked)}
                        />
                      ) : (
                        <span className="text-xs text-slate-600">—</span>
                      )}
                    </div>
                  </td>
                  <td className="px-4 py-3">
                    <div className="flex items-center justify-end gap-1.5">
                      {isPending ? (
                        <button
                          type="button"
                          onClick={() => onInspect({ kind: 'installed', extension })}
                          className="inline-flex items-center gap-1 rounded-lg bg-amber-500/20 px-2.5 py-1.5 text-xs font-semibold text-amber-200 ring-1 ring-amber-400/35 transition hover:bg-amber-500/30"
                        >
                          <ShieldAlert className="h-3.5 w-3.5" aria-hidden="true" />
                          Review
                        </button>
                      ) : (
                        <>
                          {updateEntry ? (
                            <button
                              type="button"
                              disabled={installPending}
                              onClick={() => onInstall(updateEntry)}
                              className="inline-flex items-center gap-1 rounded-lg border border-sky-400/40 bg-sky-500/15 px-2.5 py-1.5 text-xs font-semibold text-sky-200 transition hover:bg-sky-500/25 disabled:opacity-50"
                            >
                              Update
                            </button>
                          ) : null}
                          <button
                            type="button"
                            onClick={() => onInspect({ kind: 'installed', extension })}
                            aria-label={`Inspect ${extension.name}`}
                            className="rounded-lg border border-slate-700 bg-[#0b0f19] p-1.5 text-slate-300 transition hover:border-slate-500 hover:text-white"
                          >
                            <ShieldCheck className="h-4 w-4" aria-hidden="true" />
                          </button>
                          {hasConfigurableSettings(extension) ? (
                            <button
                              type="button"
                              onClick={() => onOpenSettings(extension)}
                              aria-label={`Settings for ${extension.name}`}
                              className="rounded-lg border border-slate-700 bg-[#0b0f19] p-1.5 text-slate-300 transition hover:border-sky-400/50 hover:text-sky-200"
                            >
                              <Settings className="h-4 w-4" aria-hidden="true" />
                            </button>
                          ) : null}
                        </>
                      )}
                      <button
                        type="button"
                        onClick={() => onRemove(extension)}
                        aria-label={`Remove ${extension.name}`}
                        className="rounded-lg border border-rose-500/30 bg-rose-500/10 p-1.5 text-rose-200 transition hover:bg-rose-500/20"
                      >
                        <Trash2 className="h-4 w-4" aria-hidden="true" />
                      </button>
                    </div>
                  </td>
                </tr>
              );
            })}
          </tbody>
        </table>
      </div>

      <div className="flex flex-wrap items-center justify-between gap-3 border-t border-slate-800 bg-[#0f1524] px-4 py-3 text-xs text-slate-400">
        <span>
          Showing {rangeStart}–{rangeEnd} of {totalCount}
        </span>
        <div className="flex items-center gap-2">
          <button
            type="button"
            disabled={page <= 1}
            onClick={() => onPageChange(Math.max(1, page - 1))}
            className="inline-flex items-center gap-1 rounded-lg border border-slate-700 bg-[#141c2f] px-2.5 py-1.5 text-slate-200 transition hover:bg-slate-800 disabled:opacity-40"
          >
            <ChevronLeft className="h-3.5 w-3.5" aria-hidden="true" />
            Prev
          </button>
          <span className="px-1 font-medium text-slate-300">
            {page} / {totalPages}
          </span>
          <button
            type="button"
            disabled={page >= totalPages}
            onClick={() => onPageChange(Math.min(totalPages, page + 1))}
            className="inline-flex items-center gap-1 rounded-lg border border-slate-700 bg-[#141c2f] px-2.5 py-1.5 text-slate-200 transition hover:bg-slate-800 disabled:opacity-40"
          >
            Next
            <ChevronRight className="h-3.5 w-3.5" aria-hidden="true" />
          </button>
        </div>
      </div>
    </div>
  );
}
