import { useQuery } from '@tanstack/react-query';
import { Compass, Loader2, Search, X } from 'lucide-react';
import { useState } from 'react';
import { useAuth } from '../../app/AuthGate';
import { apiFetch } from '../../core/api/client';
import {
  DISCOVER_FILTERS,
  mediaItemKey,
  type DiscoverFilter,
  type DiscoverResponse,
  type MediaItem,
  type SearchResponse,
} from '../../core/api/types';
import { EmptyState } from '../../core/ui/EmptyState';
import { MediaCard } from '../../core/ui/MediaCard';
import { MediaDetailModal } from './MediaDetailModal';

export function DiscoverPage() {
  const auth = useAuth();
  const [activeFilter, setActiveFilter] = useState<DiscoverFilter>('all');
  const [searchInput, setSearchInput] = useState('');
  const [submittedQuery, setSubmittedQuery] = useState('');
  const [selectedItem, setSelectedItem] = useState<MediaItem | null>(null);

  const isSearching = submittedQuery.trim().length > 0;

  const discoverQuery = useQuery({
    queryKey: ['discover', activeFilter],
    enabled: !isSearching,
    queryFn: () =>
      apiFetch<DiscoverResponse>(
        `/api/v1/discover?mediaType=${encodeURIComponent(activeFilter)}`,
      ),
  });

  const searchQuery = useQuery({
    queryKey: ['search', submittedQuery, activeFilter],
    enabled: isSearching,
    queryFn: () => {
      const params = new URLSearchParams({ query: submittedQuery.trim() });
      if (activeFilter !== 'all') {
        params.set('mediaType', activeFilter);
      }
      return apiFetch<SearchResponse>(`/api/v1/search?${params.toString()}`);
    },
  });

  const rails = discoverQuery.data?.rails ?? [];
  const fallbackItems = discoverQuery.data?.items ?? [];
  const searchResults = searchQuery.data?.items ?? [];

  function handleSearchSubmit(event: React.FormEvent) {
    event.preventDefault();
    setSubmittedQuery(searchInput.trim());
  }

  return (
    <div className="space-y-6">
      <div className="flex flex-col gap-4 md:flex-row md:items-end md:justify-between">
        <div>
          <h1 className="text-2xl font-bold tracking-tight text-white">Discover</h1>
          <p className="mt-1 text-sm text-slate-400">
            Browse movies, TV, anime, manga, and audio from connected providers.
          </p>
        </div>

        <form onSubmit={handleSearchSubmit} className="relative w-full md:max-w-md">
          <Search
            className="pointer-events-none absolute top-1/2 left-3.5 h-4 w-4 -translate-y-1/2 text-slate-400"
            aria-hidden="true"
          />
          <input
            type="search"
            value={searchInput}
            onChange={(event) => setSearchInput(event.target.value)}
            placeholder="Search titles across all domains…"
            aria-label="Search media"
            className="w-full rounded-xl border border-slate-700/80 bg-[#141c2f] py-2.5 pr-20 pl-10 text-sm text-white placeholder-slate-400 focus:border-indigo-500 focus:outline-none focus:ring-2 focus:ring-indigo-500/30"
          />
          {searchInput ? (
            <button
              type="button"
              onClick={() => {
                setSearchInput('');
                setSubmittedQuery('');
              }}
              aria-label="Clear search"
              className="absolute top-1/2 right-14 -translate-y-1/2 rounded-md p-1 text-slate-400 hover:text-white"
            >
              <X className="h-3.5 w-3.5" />
            </button>
          ) : null}
          <button
            type="submit"
            className="absolute top-1/2 right-1.5 -translate-y-1/2 rounded-lg bg-indigo-600 px-3 py-1.5 text-xs font-semibold text-white transition hover:bg-indigo-500"
          >
            Search
          </button>
        </form>
      </div>

      <div className="scrollbar-thin flex gap-2 overflow-x-auto pb-1" role="tablist" aria-label="Media domains">
        {DISCOVER_FILTERS.map((filter) => {
          const active = activeFilter === filter.value;
          return (
            <button
              key={filter.value}
              type="button"
              role="tab"
              aria-selected={active}
              onClick={() => setActiveFilter(filter.value)}
              className={`shrink-0 rounded-full px-4 py-1.5 text-sm font-medium transition ${
                active
                  ? 'bg-indigo-600 text-white shadow-md shadow-indigo-950/40'
                  : 'border border-slate-700/70 bg-[#141c2f] text-slate-300 hover:border-slate-600 hover:text-white'
              }`}
            >
              {filter.label}
            </button>
          );
        })}
      </div>

      {isSearching ? (
        searchQuery.isLoading ? (
          <div className="flex items-center justify-center py-16 text-slate-400">
            <Loader2 className="mr-2 h-5 w-5 animate-spin text-indigo-400" />
            Searching…
          </div>
        ) : searchQuery.isError ? (
          <EmptyState
            icon={Compass}
            title="Search failed"
            description={searchQuery.error instanceof Error ? searchQuery.error.message : 'Unable to query providers.'}
          />
        ) : searchResults.length === 0 ? (
          <EmptyState
            icon={Search}
            title="No matches found"
            description={`No titles matched "${submittedQuery}" in this domain filter.`}
          />
        ) : (
          <section className="space-y-4">
            <h2 className="text-lg font-semibold text-white">
              Search Results for &ldquo;{submittedQuery}&rdquo; ({searchResults.length})
            </h2>
            <div className="grid grid-cols-2 gap-4 sm:grid-cols-3 md:grid-cols-4 lg:grid-cols-5">
              {searchResults.map((item) => (
                <MediaCard
                  key={mediaItemKey(item)}
                  item={item}
                  effectiveAllowAdult={auth.effectiveAllowAdult}
                  onSelect={setSelectedItem}
                />
              ))}
            </div>
          </section>
        )
      ) : discoverQuery.isLoading ? (
        <div className="flex items-center justify-center py-16 text-slate-400">
          <Loader2 className="mr-2 h-5 w-5 animate-spin text-indigo-400" />
          Loading discovery rails…
        </div>
      ) : discoverQuery.isError ? (
        <EmptyState
          icon={Compass}
          title="Could not load discovery feed"
          description={discoverQuery.error instanceof Error ? discoverQuery.error.message : 'Provider request failed.'}
        />
      ) : rails.length === 0 && fallbackItems.length === 0 ? (
        <EmptyState
          icon={Compass}
          title="Nothing to discover yet"
          description="Connect a media provider or service instance in Settings to populate discovery rails."
        />
      ) : (
        <div className="space-y-8">
          {rails.map((rail) => (
            <section key={rail.id} className="space-y-3">
              <div className="flex items-center justify-between">
                <h2 className="text-lg font-semibold text-white">{rail.title}</h2>
                <span className="text-xs text-slate-500">{rail.items.length} titles</span>
              </div>
              <div className="grid grid-cols-2 gap-4 sm:grid-cols-3 md:grid-cols-4 lg:grid-cols-5">
                {rail.items.map((item) => (
                  <MediaCard
                    key={`${rail.id}:${mediaItemKey(item)}`}
                    item={item}
                    effectiveAllowAdult={auth.effectiveAllowAdult}
                    onSelect={setSelectedItem}
                  />
                ))}
              </div>
            </section>
          ))}
          {rails.length === 0 && fallbackItems.length > 0 ? (
            <div className="grid grid-cols-2 gap-4 sm:grid-cols-3 md:grid-cols-4 lg:grid-cols-5">
              {fallbackItems.map((item) => (
                <MediaCard
                  key={mediaItemKey(item)}
                  item={item}
                  effectiveAllowAdult={auth.effectiveAllowAdult}
                  onSelect={setSelectedItem}
                />
              ))}
            </div>
          ) : null}
        </div>
      )}

      <MediaDetailModal
        item={selectedItem}
        effectiveAllowAdult={auth.effectiveAllowAdult}
        onClose={() => setSelectedItem(null)}
      />
    </div>
  );
}
