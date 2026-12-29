import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { useMemo, useState, type FormEvent } from 'react';
import { ArrowDown, ArrowUp, ArrowUpDown, Download, Search } from 'lucide-react';
import type { ArrAuthStatus, ArrBaseReleaseSearchResult } from './api';
import { formatBytes } from './http';
import { useBusyIds, useDebouncedValue } from './primitives/hooks';
import { arrQueryKeys, formatActionError, useArrApi } from './queries';
import { useToast } from './Toast';
import { Badge } from './ui';

type ReleaseSortColumn = 'title' | 'indexer' | 'sizeBytes' | 'protocol' | 'seeders';

const SEARCH_DEBOUNCE_MS = 150;
const WORK_CODE_PATTERN = /(?<![A-Za-z0-9])([RBV]J\d{6,8})(?![A-Za-z0-9])/i;

function extractWorkCode(title: string): string | null {
  const match = WORK_CODE_PATTERN.exec(title);
  return match ? match[1].toUpperCase() : null;
}

export interface ProwlarrReleaseSearchPanelProps {
  searchPlaceholder: string;
  grabLabel: string;
  onError: (message: string | null) => void;
}

export function ProwlarrReleaseSearchPanel({
  searchPlaceholder,
  grabLabel,
  onError,
}: ProwlarrReleaseSearchPanelProps) {
  const api = useArrApi();
  const queryClient = useQueryClient();
  const toast = useToast();
  const [searchQuery, setSearchQuery] = useState('');
  const [submittedSearch, setSubmittedSearch] = useState<{ term: string; nonce: number } | null>(
    null,
  );
  const [releaseFilter, setReleaseFilter] = useState('');
  const [protocolFilter, setProtocolFilter] = useState('all');
  const [sortColumn, setSortColumn] = useState<ReleaseSortColumn>('sizeBytes');
  const [sortDirection, setSortDirection] = useState<'asc' | 'desc'>('desc');
  const debouncedReleaseFilter = useDebouncedValue(releaseFilter, SEARCH_DEBOUNCE_MS);
  const { addBusyId, removeBusyId, isBusy } = useBusyIds();

  const searchQueryResult = useQuery({
    queryKey: ['releases', 'search', submittedSearch?.term ?? '', submittedSearch?.nonce ?? 0],
    enabled: Boolean(submittedSearch?.term),
    gcTime: 0,
    retry: false,
    queryFn: async ({ signal }) => {
      try {
        const results = await api.searchReleases(submittedSearch!.term, signal);
        onError(null);
        return results;
      } catch (caught) {
        if (
          signal.aborted ||
          (typeof caught === 'object' &&
            caught !== null &&
            'name' in caught &&
            caught.name === 'AbortError')
        ) {
          throw caught;
        }
        const message = formatActionError(caught, 'Prowlarr release search failed.');
        onError(message);
        toast.error(message);
        throw caught;
      }
    },
  });

  const searchResults = submittedSearch ? (searchQueryResult.data ?? null) : null;
  const searching = searchQueryResult.isFetching;

  const grabMutation = useMutation({
    mutationFn: async (release: ArrBaseReleaseSearchResult) => {
      const requestedBy =
        queryClient.getQueryData<ArrAuthStatus>(arrQueryKeys.authStatus)?.username ?? 'admin';
      const created = await api.createRequest({
        externalId: extractWorkCode(release.title) ?? release.id,
        title: release.title,
        requestedBy,
        sourceUrl: release.downloadUrl,
        releaseOverride: {
          guid: release.id,
          indexerId: release.indexerId,
        },
      });
      await Promise.all([
        queryClient.invalidateQueries({ queryKey: arrQueryKeys.queue }),
        queryClient.invalidateQueries({ queryKey: arrQueryKeys.requests }),
      ]);
      return created;
    },
  });

  function handleSearch(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    const trimmed = searchQuery.trim();
    if (!trimmed) return;
    onError(null);
    setSubmittedSearch((current) => ({ term: trimmed, nonce: (current?.nonce ?? 0) + 1 }));
  }

  async function handleGrabRelease(release: ArrBaseReleaseSearchResult) {
    addBusyId(release.id);
    try {
      await grabMutation.mutateAsync(release);
      toast.success(`Queued "${release.title}" from ${release.indexer}.`);
    } catch (caught) {
      toast.error(formatActionError(caught, 'Failed to queue release.'));
    } finally {
      removeBusyId(release.id);
    }
  }

  function toggleSort(column: ReleaseSortColumn) {
    if (sortColumn === column) {
      setSortDirection((current) => (current === 'asc' ? 'desc' : 'asc'));
    } else {
      setSortColumn(column);
      setSortDirection(column === 'sizeBytes' || column === 'seeders' ? 'desc' : 'asc');
    }
  }

  const visibleReleases = useMemo(() => {
    if (!searchResults) return null;
    const normalized = debouncedReleaseFilter.trim().toLowerCase();
    const filtered = searchResults.filter((release) => {
      if (protocolFilter !== 'all' && release.protocol.toLowerCase() !== protocolFilter) {
        return false;
      }
      if (!normalized) return true;
      return `${release.title} ${release.indexer} ${release.protocol}`
        .toLowerCase()
        .includes(normalized);
    });
    const multiplier = sortDirection === 'asc' ? 1 : -1;
    return [...filtered].sort((left, right) => {
      switch (sortColumn) {
        case 'sizeBytes':
          return (left.sizeBytes - right.sizeBytes) * multiplier;
        case 'seeders':
          return ((left.seeders ?? -1) - (right.seeders ?? -1)) * multiplier;
        case 'indexer':
          return left.indexer.localeCompare(right.indexer) * multiplier;
        case 'protocol':
          return left.protocol.localeCompare(right.protocol) * multiplier;
        case 'title':
        default:
          return left.title.localeCompare(right.title) * multiplier;
      }
    });
  }, [debouncedReleaseFilter, protocolFilter, searchResults, sortColumn, sortDirection]);

  const availableProtocols = useMemo(() => {
    if (!searchResults) return [];
    return Array.from(new Set(searchResults.map((item) => item.protocol.toLowerCase()))).sort();
  }, [searchResults]);

  const hasSeeders = Boolean(searchResults?.some((item) => typeof item.seeders === 'number'));

  function renderSortIcon(column: ReleaseSortColumn) {
    if (sortColumn !== column) return <ArrowUpDown className="h-3.5 w-3.5 text-slate-600" />;
    return sortDirection === 'asc' ? (
      <ArrowUp className="h-3.5 w-3.5 text-[var(--arr-accent-text)]" />
    ) : (
      <ArrowDown className="h-3.5 w-3.5 text-[var(--arr-accent-text)]" />
    );
  }

  return (
    <section className="rounded-xl border border-[#1F2638] bg-[#111520] p-4">
      <form onSubmit={handleSearch} className="flex flex-col gap-2 sm:flex-row">
        <div className="relative flex-1">
          <Search className="pointer-events-none absolute top-1/2 left-3 h-4 w-4 -translate-y-1/2 text-slate-500" />
          <input
            type="search"
            aria-label="Search releases"
            value={searchQuery}
            onChange={(event) => setSearchQuery(event.target.value)}
            placeholder={searchPlaceholder}
            className="w-full rounded-lg border border-[#263049] bg-[#0B0D14] py-2 pr-3 pl-9 text-sm text-white placeholder-slate-500 focus:border-[var(--arr-accent-border)] focus:outline-none"
          />
        </div>
        <button
          type="submit"
          disabled={searching || !searchQuery.trim()}
          className="inline-flex items-center justify-center gap-2 rounded-lg bg-[var(--arr-accent-btn-bg)] px-4 py-2 text-sm font-semibold text-[var(--arr-accent-btn-fg)] transition hover:bg-[var(--arr-accent-btn-hover)] disabled:opacity-50"
        >
          <Search className="h-4 w-4" />
          {searching ? 'Searching…' : 'Search Releases'}
        </button>
      </form>

      {searchResults ? (
        <div className="mt-4 space-y-3">
          {searchResults.length > 0 ? (
            <div className="flex flex-col gap-2 sm:flex-row sm:items-center">
              <div className="relative flex-1 sm:max-w-xs">
                <Search className="pointer-events-none absolute top-1/2 left-2.5 h-3.5 w-3.5 -translate-y-1/2 text-slate-500" />
                <input
                  type="search"
                  aria-label="Filter results"
                  value={releaseFilter}
                  onChange={(event) => setReleaseFilter(event.target.value)}
                  placeholder="Filter results…"
                  className="w-full rounded-lg border border-[#232B40] bg-[#0B0D14] py-1.5 pr-3 pl-8 text-xs text-white placeholder-slate-500 focus:border-[var(--arr-accent-border)] focus:outline-none"
                />
              </div>
              <select
                aria-label="Filter protocol"
                value={protocolFilter}
                onChange={(event) => setProtocolFilter(event.target.value)}
                className="rounded-lg border border-[#232B40] bg-[#0B0D14] px-2.5 py-1.5 text-xs text-white focus:border-[var(--arr-accent-border)] focus:outline-none"
              >
                <option value="all">All protocols</option>
                {availableProtocols.map((protocol) => (
                  <option key={protocol} value={protocol}>
                    {protocol.toUpperCase()}
                  </option>
                ))}
              </select>
            </div>
          ) : null}

          {visibleReleases && visibleReleases.length === 0 ? (
            <p className="py-6 text-center text-xs text-slate-500">
              No releases matched your query.
            </p>
          ) : visibleReleases ? (
            <div className="overflow-x-auto">
              <table className="w-full text-left text-sm">
                <thead className="border-b border-[#1F2638] text-[11px] uppercase tracking-wide text-slate-500">
                  <tr>
                    <th
                      className="py-2 pr-4 font-medium"
                      aria-sort={
                        sortColumn === 'title'
                          ? sortDirection === 'asc'
                            ? 'ascending'
                            : 'descending'
                          : 'none'
                      }
                    >
                      <button
                        type="button"
                        onClick={() => toggleSort('title')}
                        className="inline-flex items-center gap-1 hover:text-slate-200"
                      >
                        Release
                        {renderSortIcon('title')}
                      </button>
                    </th>
                    <th
                      className="py-2 pr-4 font-medium"
                      aria-sort={
                        sortColumn === 'indexer'
                          ? sortDirection === 'asc'
                            ? 'ascending'
                            : 'descending'
                          : 'none'
                      }
                    >
                      <button
                        type="button"
                        onClick={() => toggleSort('indexer')}
                        className="inline-flex items-center gap-1 hover:text-slate-200"
                      >
                        Indexer
                        {renderSortIcon('indexer')}
                      </button>
                    </th>
                    <th
                      className="py-2 pr-4 font-medium"
                      aria-sort={
                        sortColumn === 'sizeBytes'
                          ? sortDirection === 'asc'
                            ? 'ascending'
                            : 'descending'
                          : 'none'
                      }
                    >
                      <button
                        type="button"
                        onClick={() => toggleSort('sizeBytes')}
                        className="inline-flex items-center gap-1 hover:text-slate-200"
                      >
                        Size
                        {renderSortIcon('sizeBytes')}
                      </button>
                    </th>
                    {hasSeeders ? (
                      <th
                        className="py-2 pr-4 font-medium"
                        aria-sort={
                          sortColumn === 'seeders'
                            ? sortDirection === 'asc'
                              ? 'ascending'
                              : 'descending'
                            : 'none'
                        }
                      >
                        <button
                          type="button"
                          onClick={() => toggleSort('seeders')}
                          className="inline-flex items-center gap-1 hover:text-slate-200"
                        >
                          Seeders
                          {renderSortIcon('seeders')}
                        </button>
                      </th>
                    ) : null}
                    <th
                      className="py-2 pr-4 font-medium"
                      aria-sort={
                        sortColumn === 'protocol'
                          ? sortDirection === 'asc'
                            ? 'ascending'
                            : 'descending'
                          : 'none'
                      }
                    >
                      <button
                        type="button"
                        onClick={() => toggleSort('protocol')}
                        className="inline-flex items-center gap-1 hover:text-slate-200"
                      >
                        Protocol
                        {renderSortIcon('protocol')}
                      </button>
                    </th>
                    <th className="py-2 text-right font-medium">Action</th>
                  </tr>
                </thead>
                <tbody className="divide-y divide-[#1A2030]">
                  {visibleReleases.map((release) => (
                    <tr
                      key={`${release.indexerId}:${release.id}`}
                      className="hover:bg-[#151B2A]"
                    >
                      <td className="py-2.5 pr-4 font-medium text-slate-100">{release.title}</td>
                      <td className="py-2.5 pr-4 text-xs text-slate-400">{release.indexer}</td>
                      <td className="py-2.5 pr-4 text-xs text-slate-300 tabular-nums">
                        {formatBytes(release.sizeBytes)}
                      </td>
                      {hasSeeders ? (
                        <td className="py-2.5 pr-4 text-xs text-slate-300 tabular-nums">
                          {release.seeders ?? '—'}
                        </td>
                      ) : null}
                      <td className="py-2.5 pr-4">
                        <Badge>{release.protocol.toUpperCase()}</Badge>
                      </td>
                      <td className="py-2.5 text-right">
                        <button
                          type="button"
                          disabled={isBusy(release.id)}
                          onClick={() => void handleGrabRelease(release)}
                          className="inline-flex items-center gap-1 rounded-lg bg-[var(--arr-accent-btn-bg)] px-2.5 py-1 text-xs font-semibold text-[var(--arr-accent-btn-fg)] transition hover:bg-[var(--arr-accent-btn-hover)] disabled:opacity-50"
                        >
                          <Download className="h-3.5 w-3.5" />
                          {grabLabel}
                        </button>
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          ) : null}
        </div>
      ) : (
        <p className="py-8 text-center text-xs text-slate-500">
          Enter a query to search configured Prowlarr indexers.
        </p>
      )}
    </section>
  );
}
