import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import {
  ChevronLeft,
  ChevronRight,
  Download,
  FolderGit2,
  Puzzle,
  RefreshCw,
  RotateCcw,
  Search,
  Settings,
  ShieldAlert,
  ShieldCheck,
  Trash2,
  X,
} from 'lucide-react';
import { useEffect, useMemo, useRef, useState } from 'react';
import { Link } from 'react-router-dom';
import { useAuth } from '../../app/AuthGate';
import { ApiError } from '../../core/api/client';
import {
  approveExtension,
  getExtensions,
  installExtension,
  removeExtension,
  restoreBuiltinExtensions,
  updateExtensionFlags,
} from '../../core/api/extensions';
import { invalidateExtensionQueries } from '../../core/api/invalidate';
import type { AvailableRepoEntry, InstalledExtension } from '../../core/api/types';
import { useDebouncedValue } from '../../core/hooks/useDebouncedValue';
import { Badge, type BadgeTone } from '../../core/ui/Badge';
import { ConfirmDialog } from '../../core/ui/ConfirmDialog';
import { EmptyState } from '../../core/ui/EmptyState';
import { LoadingState } from '../../core/ui/LoadingState';
import { QueryErrorBanner } from '../../core/ui/QueryErrorBanner';
import { SearchableSelect, type SearchableSelectOption } from '../../core/ui/SearchableSelect';
import { ToggleSwitch } from '../../core/ui/ToggleSwitch';
import { useToast } from '../../core/ui/ToastProvider';
import { ExtensionReposModal } from './ExtensionReposModal';
import { ExtensionSettingsModal } from './ExtensionSettingsModal';
import { ExtensionTrustModal, type TrustInspectionTarget } from './ExtensionTrustModal';

type ExtensionTab = 'review' | 'installed' | 'available' | 'all';

type ExtensionRow =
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

const PAGE_SIZE = 50;
const SEARCH_DEBOUNCE_MS = 150;
const LANGUAGE_STORAGE_KEY = 'uniseerr.extensions.languageFilter';
const BUILTIN_EXTENSION_IDS = ['tmdb', 'anilist'] as const;

function readPersistedLanguage(): string {
  try {
    return window.localStorage.getItem(LANGUAGE_STORAGE_KEY) ?? '';
  } catch {
    return '';
  }
}

function writePersistedLanguage(value: string): void {
  try {
    if (value) {
      window.localStorage.setItem(LANGUAGE_STORAGE_KEY, value);
    } else {
      window.localStorage.removeItem(LANGUAGE_STORAGE_KEY);
    }
  } catch {
    // Ignore storage access errors in restricted browsers.
  }
}

function formatVersion(version: string): string {
  const trimmed = version.trim();
  if (!trimmed) {
    return '—';
  }
  return trimmed.startsWith('v') || trimmed.startsWith('V') ? trimmed : `v${trimmed}`;
}

function formatLanguages(languages: readonly string[]): string {
  if (languages.length === 0) {
    return '—';
  }
  if (languages.length <= 3) {
    return languages.join(', ');
  }
  return `${languages.slice(0, 3).join(', ')} +${languages.length - 3}`;
}

function ratingTone(rating: string): BadgeTone {
  switch (rating) {
    case 'safe':
      return 'sky';
    case 'adult':
      return 'rose';
    default:
      return 'amber';
  }
}

export function ExtensionsPage() {
  const auth = useAuth();
  const isAdmin = auth.user?.role === 'admin';
  const queryClient = useQueryClient();
  const { pushToast } = useToast();

  const [activeTab, setActiveTab] = useState<ExtensionTab>('installed');
  const initializedTabRef = useRef(false);
  const [searchInput, setSearchInput] = useState('');
  const debouncedSearch = useDebouncedValue(searchInput, SEARCH_DEBOUNCE_MS);
  const [languageFilter, setLanguageFilter] = useState<string>(readPersistedLanguage);
  const [repoFilter, setRepoFilter] = useState('');
  const [ratingFilter, setRatingFilter] = useState('');
  const [page, setPage] = useState(1);

  const [reposOpen, setReposOpen] = useState(false);
  const [trustTarget, setTrustTarget] = useState<TrustInspectionTarget | null>(null);
  const [trustError, setTrustError] = useState<string | null>(null);
  const [settingsTarget, setSettingsTarget] = useState<InstalledExtension | null>(null);
  const [removeTarget, setRemoveTarget] = useState<InstalledExtension | null>(null);

  const extensionsQuery = useQuery({
    queryKey: ['extensions'],
    enabled: isAdmin,
    queryFn: getExtensions,
  });

  const installedItems = extensionsQuery.data?.items ?? [];
  const availableItems = extensionsQuery.data?.available ?? [];
  const repos = extensionsQuery.data?.repos ?? [];

  const resolvedTrustTarget = useMemo<TrustInspectionTarget | null>(() => {
    if (!trustTarget || trustTarget.kind !== 'installed') {
      return trustTarget;
    }
    const latest = installedItems.find((item) => item.id === trustTarget.extension.id);
    return latest ? { kind: 'installed', extension: latest } : trustTarget;
  }, [installedItems, trustTarget]);

  useEffect(() => {
    if (!initializedTabRef.current && extensionsQuery.isSuccess) {
      initializedTabRef.current = true;
      setActiveTab(installedItems.length > 0 ? 'installed' : 'available');
    }
  }, [extensionsQuery.isSuccess, installedItems.length]);

  const missingBuiltins = useMemo(() => {
    const installedIds = new Set(installedItems.map((entry) => entry.id));
    return BUILTIN_EXTENSION_IDS.some((id) => !installedIds.has(id));
  }, [installedItems]);

  const repoNameById = useMemo(() => {
    const map = new Map<string, string>();
    for (const repo of repos) {
      map.set(repo.id, repo.name);
    }
    return map;
  }, [repos]);

  const allRows = useMemo<ExtensionRow[]>(() => {
    const updateByExtensionId = new Map<string, AvailableRepoEntry>();
    for (const entry of availableItems) {
      if (entry.installed && entry.updateAvailable && !updateByExtensionId.has(entry.id)) {
        updateByExtensionId.set(entry.id, entry);
      }
    }

    const installedRows: ExtensionRow[] = [...installedItems]
      .sort((left, right) => {
        const leftPending = left.status === 'pending_approval' ? 0 : 1;
        const rightPending = right.status === 'pending_approval' ? 0 : 1;
        if (leftPending !== rightPending) {
          return leftPending - rightPending;
        }
        return left.name.localeCompare(right.name);
      })
      .map((extension) => ({
        kind: 'installed',
        key: `installed:${extension.id}`,
        extension,
        updateEntry: updateByExtensionId.get(extension.id),
      }));

    const availableRows: ExtensionRow[] = [...availableItems]
      .filter((entry) => !entry.installed)
      .sort((left, right) => left.name.localeCompare(right.name))
      .map((entry) => ({
        kind: 'available',
        key: `available:${entry.repoId}:${entry.id}`,
        entry,
      }));

    return [...installedRows, ...availableRows];
  }, [availableItems, installedItems]);

  const pendingReviewCount = useMemo(
    () => installedItems.filter((entry) => entry.status === 'pending_approval').length,
    [installedItems],
  );

  const effectiveTab: ExtensionTab =
    activeTab === 'review' && pendingReviewCount === 0
      ? installedItems.length > 0
        ? 'installed'
        : 'available'
      : activeTab;

  useEffect(() => {
    if (
      initializedTabRef.current &&
      extensionsQuery.isSuccess &&
      activeTab === 'review' &&
      pendingReviewCount === 0
    ) {
      setActiveTab(installedItems.length > 0 ? 'installed' : 'available');
    }
  }, [activeTab, extensionsQuery.isSuccess, installedItems.length, pendingReviewCount]);

  useEffect(() => {
    setPage(1);
  }, [effectiveTab, debouncedSearch, languageFilter, repoFilter, ratingFilter]);

  useEffect(() => {
    if (!auth.effectiveAllowAdult && ratingFilter === 'adult') {
      setRatingFilter('');
    }
  }, [auth.effectiveAllowAdult, ratingFilter]);

  const availableUninstalledCount = useMemo(
    () => availableItems.filter((entry) => !entry.installed).length,
    [availableItems],
  );

  const languageOptions = useMemo<SearchableSelectOption[]>(() => {
    const langs = new Set<string>();
    for (const item of installedItems) {
      for (const lang of item.languages) {
        if (lang.trim()) {
          langs.add(lang.trim());
        }
      }
    }
    for (const entry of availableItems) {
      for (const lang of entry.languages) {
        if (lang.trim()) {
          langs.add(lang.trim());
        }
      }
    }
    return [
      { value: '', label: 'All Languages' },
      ...Array.from(langs)
        .sort((a, b) => a.localeCompare(b))
        .map((lang) => ({ value: lang, label: lang })),
    ];
  }, [availableItems, installedItems]);

  const repoOptions = useMemo<SearchableSelectOption[]>(() => {
    const seen = new Map<string, string>();
    for (const repo of repos) {
      seen.set(repo.id, repo.name);
    }
    for (const entry of availableItems) {
      if (!seen.has(entry.repoId)) {
        seen.set(entry.repoId, entry.repoName ?? entry.repoId);
      }
    }
    return [
      { value: '', label: 'All Repositories' },
      ...Array.from(seen.entries())
        .sort((a, b) => a[1].localeCompare(b[1]))
        .map(([id, label]) => ({ value: id, label })),
    ];
  }, [availableItems, repos]);

  const filteredRows = useMemo(() => {
    const normalizedQuery = debouncedSearch.trim().toLowerCase();
    const normalizedLang = languageFilter.trim().toLowerCase();
    const normalizedRating = ratingFilter.trim().toLowerCase();

    return allRows.filter((row) => {
      if (effectiveTab === 'review') {
        if (row.kind !== 'installed' || row.extension.status !== 'pending_approval') {
          return false;
        }
      } else if (effectiveTab === 'installed') {
        if (row.kind !== 'installed') {
          return false;
        }
      } else if (effectiveTab === 'available') {
        if (row.kind !== 'available') {
          return false;
        }
      }

      const name = row.kind === 'installed' ? row.extension.name : row.entry.name;
      const id = row.kind === 'installed' ? row.extension.id : row.entry.id;
      const description =
        row.kind === 'installed' ? row.extension.description : row.entry.description;
      const languages = row.kind === 'installed' ? row.extension.languages : row.entry.languages;
      const rating = row.kind === 'installed' ? row.extension.contentRating : row.entry.contentRating;
      const sourceRepoId =
        row.kind === 'installed' ? row.extension.sourceRepoId ?? '' : row.entry.repoId;
      const sourceRepoName =
        row.kind === 'installed'
          ? (sourceRepoId ? repoNameById.get(sourceRepoId) ?? '' : '')
          : row.entry.repoName ?? repoNameById.get(row.entry.repoId) ?? '';

      if (normalizedLang && !languages.some((lang) => lang.toLowerCase() === normalizedLang)) {
        return false;
      }
      if (repoFilter && sourceRepoId !== repoFilter) {
        return false;
      }
      if (normalizedRating && rating.toLowerCase() !== normalizedRating) {
        return false;
      }
      if (normalizedQuery) {
        const haystack = [name, id, description, sourceRepoName, ...languages]
          .join(' ')
          .toLowerCase();
        if (!haystack.includes(normalizedQuery)) {
          return false;
        }
      }
      return true;
    });
  }, [effectiveTab, allRows, debouncedSearch, languageFilter, ratingFilter, repoFilter, repoNameById]);

  const totalPages = Math.max(1, Math.ceil(filteredRows.length / PAGE_SIZE));
  const clampedPage = Math.min(page, totalPages);
  const startIndex = (clampedPage - 1) * PAGE_SIZE;
  const pageRows = filteredRows.slice(startIndex, startIndex + PAGE_SIZE);
  const rangeStart = filteredRows.length === 0 ? 0 : startIndex + 1;
  const rangeEnd = Math.min(startIndex + PAGE_SIZE, filteredRows.length);

  const installMutation = useMutation({
    mutationFn: (entry: AvailableRepoEntry) =>
      installExtension({ repoId: entry.repoId, extensionId: entry.id }),
    onSuccess: async (installed) => {
      pushToast(`Installed "${installed.name}" — review to approve`, 'success');
      setTrustError(null);
      setTrustTarget({ kind: 'installed', extension: installed });
      await invalidateExtensionQueries(queryClient);
    },
    onError: (error) => {
      const message = error instanceof ApiError ? error.message : 'Unable to install extension.';
      setTrustError(message);
      pushToast(message, 'error');
    },
  });

  const approveMutation = useMutation({
    mutationFn: (extension: InstalledExtension) =>
      approveExtension(extension.id, extension.expectedSha256),
    onSuccess: async (approved) => {
      pushToast(`Approved "${approved.name}"`, 'success');
      setTrustError(null);
      setTrustTarget(null);
      await invalidateExtensionQueries(queryClient);
    },
    onError: (error) => {
      const message = error instanceof ApiError ? error.message : 'Approval failed.';
      setTrustError(message);
      pushToast(message, 'error');
      void invalidateExtensionQueries(queryClient);
    },
  });

  const toggleFlagMutation = useMutation({
    mutationFn: ({
      id,
      patch,
    }: {
      id: string;
      patch: { enabled?: boolean; showInDiscover?: boolean };
    }) => updateExtensionFlags(id, patch),
    onSuccess: async () => {
      await invalidateExtensionQueries(queryClient);
    },
    onError: (error) => {
      pushToast(
        error instanceof ApiError ? error.message : 'Unable to update extension.',
        'error',
      );
      void invalidateExtensionQueries(queryClient);
    },
  });

  const removeMutation = useMutation({
    mutationFn: (extension: InstalledExtension) => removeExtension(extension.id),
    onSuccess: async (_data, extension) => {
      pushToast(`Removed "${extension.name}"`, 'success');
      setRemoveTarget(null);
      setTrustTarget(null);
      await invalidateExtensionQueries(queryClient);
    },
    onError: (error) => {
      pushToast(
        error instanceof ApiError ? error.message : 'Unable to remove extension.',
        'error',
      );
    },
  });

  const restoreMutation = useMutation({
    mutationFn: restoreBuiltinExtensions,
    onSuccess: async (result) => {
      const count = result.restored.length;
      pushToast(
        count > 0 ? `Restored ${count} built-in extension${count === 1 ? '' : 's'}` : 'All built-ins already installed',
        'success',
      );
      await invalidateExtensionQueries(queryClient);
    },
    onError: (error) => {
      pushToast(
        error instanceof ApiError ? error.message : 'Unable to restore built-in extensions.',
        'error',
      );
    },
  });

  if (!isAdmin) {
    return (
      <EmptyState
        icon={ShieldAlert}
        title="Administrator Access Required"
        description="Only administrators can manage metadata extensions and repositories."
        action={
          <Link
            to="/"
            className="inline-flex items-center rounded-xl bg-sky-600 px-4 py-2 text-sm font-semibold text-white transition hover:bg-sky-500"
          >
            Back to Discover
          </Link>
        }
      />
    );
  }

  function handleLanguageChange(value: string) {
    setLanguageFilter(value);
    writePersistedLanguage(value);
  }

  const tabs: Array<{ id: ExtensionTab; label: string; count?: number }> = [
    ...(pendingReviewCount > 0
      ? [{ id: 'review' as const, label: 'Review', count: pendingReviewCount }]
      : []),
    { id: 'installed', label: 'Installed', count: installedItems.length },
    { id: 'available', label: 'Available', count: availableUninstalledCount },
    { id: 'all', label: 'All', count: allRows.length },
  ];

  const isTrustBusy =
    installMutation.isPending ||
    approveMutation.isPending ||
    toggleFlagMutation.isPending ||
    removeMutation.isPending;

  return (
    <div className="space-y-5">
      <div className="flex flex-wrap items-center justify-between gap-3">
        <h1 className="text-2xl font-bold tracking-tight text-white">Extensions</h1>

        <div className="flex flex-wrap items-center gap-2">
          {missingBuiltins ? (
            <button
              type="button"
              disabled={restoreMutation.isPending}
              onClick={() => restoreMutation.mutate()}
              className="inline-flex items-center gap-1.5 rounded-xl border border-sky-400/40 bg-sky-500/15 px-3.5 py-2 text-xs font-semibold text-sky-200 transition hover:bg-sky-500/25 disabled:opacity-50"
            >
              <RotateCcw className="h-3.5 w-3.5" aria-hidden="true" />
              Restore Built-ins
            </button>
          ) : null}

          <button
            type="button"
            onClick={() => setReposOpen(true)}
            className="inline-flex items-center gap-1.5 rounded-xl border border-slate-700 bg-[#141c2f] px-3.5 py-2 text-xs font-medium text-slate-200 transition hover:border-slate-600 hover:bg-[#1c263f] hover:text-white"
          >
            <FolderGit2 className="h-3.5 w-3.5" aria-hidden="true" />
            Repos
            {repos.length > 0 ? (
              <span className="rounded-full bg-slate-800 px-1.5 py-0.5 text-[10px] text-slate-300">
                {repos.length}
              </span>
            ) : null}
          </button>

          <button
            type="button"
            disabled={extensionsQuery.isFetching}
            onClick={() => void extensionsQuery.refetch()}
            className="inline-flex items-center gap-1.5 rounded-xl border border-slate-700 bg-[#141c2f] px-3.5 py-2 text-xs font-medium text-slate-200 transition hover:border-slate-600 hover:bg-[#1c263f] hover:text-white disabled:opacity-50"
          >
            <RefreshCw
              className={`h-3.5 w-3.5 ${extensionsQuery.isFetching ? 'animate-spin' : ''}`}
              aria-hidden="true"
            />
            Refresh
          </button>
        </div>
      </div>

      <div className="scrollbar-none flex gap-2 overflow-x-auto border-b border-slate-800 pb-3" role="tablist" aria-label="Extension views">
        {tabs.map((tab) => {
          const active = effectiveTab === tab.id;
          return (
            <button
              key={tab.id}
              type="button"
              role="tab"
              aria-selected={active}
              onClick={() => setActiveTab(tab.id)}
              className={`inline-flex shrink-0 items-center gap-2 rounded-xl px-3.5 py-1.5 text-sm font-medium transition ${
                active
                  ? 'bg-sky-600 text-white shadow-md shadow-sky-950/50'
                  : 'bg-[#141c2f] text-slate-300 hover:bg-[#1c263f] hover:text-white'
              }`}
            >
              <span>{tab.label}</span>
              {typeof tab.count === 'number' ? (
                <span
                  className={`rounded-full px-1.5 py-0.5 text-[10px] font-semibold ${
                    active
                      ? 'bg-white/20 text-white'
                      : tab.id === 'review'
                        ? 'bg-amber-500/20 text-amber-200'
                        : 'bg-slate-800 text-slate-300'
                  }`}
                >
                  {tab.count}
                </span>
              ) : null}
            </button>
          );
        })}
      </div>

      <div className="grid gap-3 md:grid-cols-[1fr_180px_190px_140px]">
        <div className="relative">
          <Search
            className="pointer-events-none absolute top-1/2 left-3.5 h-4 w-4 -translate-y-1/2 text-slate-400"
            aria-hidden="true"
          />
          <input
            type="search"
            value={searchInput}
            onChange={(event) => setSearchInput(event.target.value)}
            placeholder="Search extensions…"
            aria-label="Search extensions"
            className="w-full rounded-xl border border-slate-700/80 bg-[#0b0f19] py-2 pr-9 pl-10 text-sm text-white placeholder-slate-400 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
          />
          {searchInput ? (
            <button
              type="button"
              onClick={() => setSearchInput('')}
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
          onChange={handleLanguageChange}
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
          onChange={setRepoFilter}
          placeholder="All Repositories"
          searchPlaceholder="Filter repositories…"
          emptyMessage="No repositories found."
          ariaLabel="Repository filter"
          clearable={Boolean(repoFilter)}
          clearLabel="Clear repository filter"
        />

        <select
          value={ratingFilter}
          onChange={(event) => setRatingFilter(event.target.value)}
          aria-label="Rating filter"
          className="rounded-xl border border-slate-700/80 bg-[#0b0f19] px-3 py-2 text-sm text-slate-100 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
        >
          <option value="">All Ratings</option>
          <option value="safe">Safe</option>
          <option value="mixed">Mixed</option>
          {auth.effectiveAllowAdult ? <option value="adult">Adult</option> : null}
        </select>
      </div>

      {extensionsQuery.isLoading ? (
        <LoadingState label="Loading extensions…" className="py-16" />
      ) : extensionsQuery.isError ? (
        <QueryErrorBanner
          error={extensionsQuery.error}
          fallbackMessage="Unable to load extensions."
          onRetry={() => void extensionsQuery.refetch()}
        />
      ) : filteredRows.length === 0 ? (
        <EmptyState
          icon={Puzzle}
          title={effectiveTab === 'available' && repos.length === 0 ? 'No repositories added' : 'No matching extensions'}
          description={
            effectiveTab === 'available' && repos.length === 0
              ? 'Add an HTTPS extension repository to browse and install metadata extensions.'
              : 'Try adjusting your active tab or filters.'
          }
          action={
            effectiveTab === 'available' && repos.length === 0 ? (
              <button
                type="button"
                onClick={() => setReposOpen(true)}
                className="inline-flex items-center gap-1.5 rounded-xl bg-sky-600 px-4 py-2 text-sm font-semibold text-white transition hover:bg-sky-500"
              >
                <FolderGit2 className="h-4 w-4" aria-hidden="true" />
                Manage Repos
              </button>
            ) : undefined
          }
        />
      ) : (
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
                {pageRows.map((row) => {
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
                              onClick={() => {
                                setTrustError(null);
                                setTrustTarget({ kind: 'available', entry });
                              }}
                              aria-label={`Inspect ${entry.name}`}
                              className="rounded-lg border border-slate-700 bg-[#0b0f19] p-1.5 text-slate-300 transition hover:border-slate-500 hover:text-white"
                            >
                              <ShieldCheck className="h-4 w-4" aria-hidden="true" />
                            </button>
                            <button
                              type="button"
                              disabled={installMutation.isPending}
                              onClick={() => installMutation.mutate(entry)}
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
                              disabled={toggleFlagMutation.isPending}
                              label={`Show ${extension.name} in Discover`}
                              onChange={(nextChecked) =>
                                toggleFlagMutation.mutate({
                                  id: extension.id,
                                  patch: { showInDiscover: nextChecked },
                                })
                              }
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
                              onClick={() => {
                                setTrustError(null);
                                setTrustTarget({ kind: 'installed', extension });
                              }}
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
                                  disabled={installMutation.isPending}
                                  onClick={() => installMutation.mutate(updateEntry)}
                                  className="inline-flex items-center gap-1 rounded-lg border border-sky-400/40 bg-sky-500/15 px-2.5 py-1.5 text-xs font-semibold text-sky-200 transition hover:bg-sky-500/25 disabled:opacity-50"
                                >
                                  Update
                                </button>
                              ) : null}
                              <button
                                type="button"
                                onClick={() => {
                                  setTrustError(null);
                                  setTrustTarget({ kind: 'installed', extension });
                                }}
                                aria-label={`Inspect ${extension.name}`}
                                className="rounded-lg border border-slate-700 bg-[#0b0f19] p-1.5 text-slate-300 transition hover:border-slate-500 hover:text-white"
                              >
                                <ShieldCheck className="h-4 w-4" aria-hidden="true" />
                              </button>
                              {extension.settingsSchema.length > 0 ||
                              (Boolean(extension.jpProxyPolicy) &&
                                extension.jpProxyPolicy !== 'never') ||
                              Boolean(extension.authLogin) ? (
                                <button
                                  type="button"
                                  onClick={() => setSettingsTarget(extension)}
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
                            onClick={() => setRemoveTarget(extension)}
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
              Showing {rangeStart}–{rangeEnd} of {filteredRows.length}
            </span>
            <div className="flex items-center gap-2">
              <button
                type="button"
                disabled={clampedPage <= 1}
                onClick={() => setPage((current) => Math.max(1, current - 1))}
                className="inline-flex items-center gap-1 rounded-lg border border-slate-700 bg-[#141c2f] px-2.5 py-1.5 text-slate-200 transition hover:bg-slate-800 disabled:opacity-40"
              >
                <ChevronLeft className="h-3.5 w-3.5" aria-hidden="true" />
                Prev
              </button>
              <span className="px-1 font-medium text-slate-300">
                {clampedPage} / {totalPages}
              </span>
              <button
                type="button"
                disabled={clampedPage >= totalPages}
                onClick={() => setPage((current) => Math.min(totalPages, current + 1))}
                className="inline-flex items-center gap-1 rounded-lg border border-slate-700 bg-[#141c2f] px-2.5 py-1.5 text-slate-200 transition hover:bg-slate-800 disabled:opacity-40"
              >
                Next
                <ChevronRight className="h-3.5 w-3.5" aria-hidden="true" />
              </button>
            </div>
          </div>
        </div>
      )}

      <ExtensionReposModal open={reposOpen} repos={repos} onClose={() => setReposOpen(false)} />

      <ExtensionTrustModal
        target={resolvedTrustTarget}
        busy={isTrustBusy}
        error={trustError}
        onClose={() => {
          setTrustTarget(null);
          setTrustError(null);
        }}
        onInstall={(entry) => installMutation.mutate(entry)}
        onApprove={(extension) => approveMutation.mutate(extension)}
        onReject={(extension) => {
          if (extension.status === 'pending_approval') {
            setRemoveTarget(extension);
          } else {
            toggleFlagMutation.mutate(
              { id: extension.id, patch: { enabled: false } },
              {
                onSuccess: () => {
                  pushToast(`Disabled "${extension.name}"`, 'success');
                  setTrustTarget(null);
                },
              },
            );
          }
        }}
      />

      <ExtensionSettingsModal
        key={settingsTarget?.id ?? 'closed'}
        extension={settingsTarget}
        onClose={() => setSettingsTarget(null)}
      />

      <ConfirmDialog
        open={Boolean(removeTarget)}
        title={`Remove "${removeTarget?.name ?? ''}"?`}
        description={
          removeTarget?.isBuiltin ? (
            <span>
              This is a built-in metadata extension. Removing it records a tombstone so it stays
              removed across restarts. You can bring it back anytime using{' '}
              <strong className="text-white">Restore Built-ins</strong>.
            </span>
          ) : (
            'The extension script will be deleted from this server and removed from Discover.'
          )
        }
        confirmLabel="Remove"
        busy={removeMutation.isPending}
        onCancel={() => setRemoveTarget(null)}
        onConfirm={() => {
          if (removeTarget) {
            removeMutation.mutate(removeTarget);
          }
        }}
      />
    </div>
  );
}
