import {
  SearchableSelect,
  type SearchableSelectOption,
} from '@uniseerr/arr-ui/primitives';
import { Search, X } from 'lucide-react';

export function ExtensionFilterBar({
  searchInput,
  languageFilter,
  repoFilter,
  ratingFilter,
  languageOptions,
  repoOptions,
  effectiveAllowAdult,
  onSearchChange,
  onLanguageChange,
  onRepoChange,
  onRatingChange,
}: {
  searchInput: string;
  languageFilter: string;
  repoFilter: string;
  ratingFilter: string;
  languageOptions: SearchableSelectOption[];
  repoOptions: SearchableSelectOption[];
  effectiveAllowAdult: boolean;
  onSearchChange: (value: string) => void;
  onLanguageChange: (value: string) => void;
  onRepoChange: (value: string) => void;
  onRatingChange: (value: string) => void;
}) {
  return (
    <div className="grid gap-3 md:grid-cols-[1fr_180px_190px_140px]">
      <div className="relative">
        <Search
          className="pointer-events-none absolute top-1/2 left-3.5 h-4 w-4 -translate-y-1/2 text-slate-400"
          aria-hidden="true"
        />
        <input
          type="search"
          value={searchInput}
          onChange={(event) => onSearchChange(event.target.value)}
          placeholder="Search extensions…"
          aria-label="Search extensions"
          className="w-full rounded-xl border border-slate-700/80 bg-[#0b0f19] py-2 pr-9 pl-10 text-sm text-white placeholder-slate-400 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
        />
        {searchInput ? (
          <button
            type="button"
            onClick={() => onSearchChange('')}
            aria-label="Clear extension search"
            className="absolute top-1/2 right-2.5 -translate-y-1/2 rounded p-1 text-slate-400 hover:text-white"
          >
            <X className="h-3.5 w-3.5" aria-hidden="true" />
          </button>
        ) : null}
      </div>

      <SearchableSelect
        options={languageOptions}
        value={languageFilter}
        onChange={onLanguageChange}
        placeholder="All Languages"
        searchPlaceholder="Filter languages…"
        emptyMessage="No languages found."
        ariaLabel="Language filter"
        clearable={Boolean(languageFilter)}
        clearLabel="Clear language filter"
      />

      <SearchableSelect
        options={repoOptions}
        value={repoFilter}
        onChange={onRepoChange}
        placeholder="All Repositories"
        searchPlaceholder="Filter repositories…"
        emptyMessage="No repositories found."
        ariaLabel="Repository filter"
        clearable={Boolean(repoFilter)}
        clearLabel="Clear repository filter"
      />

      <select
        value={ratingFilter}
        onChange={(event) => onRatingChange(event.target.value)}
        aria-label="Rating filter"
        className="rounded-xl border border-slate-700/80 bg-[#0b0f19] px-3 py-2 text-sm text-slate-100 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
      >
        <option value="">All Ratings</option>
        <option value="safe">Safe</option>
        <option value="mixed">Mixed</option>
        {effectiveAllowAdult ? <option value="adult">Adult</option> : null}
      </select>
    </div>
  );
}
