import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import {
  ConfirmDialog,
  useDebouncedValue,
  useToast,
  type SearchableSelectOption,
} from '@uniseerr/arr-ui/primitives';
import { FolderGit2, Puzzle, RefreshCw, RotateCcw } from 'lucide-react';
import { useEffect, useMemo, useState } from 'react';
import { useSearchParams } from 'react-router-dom';
import { useAuth } from '../../app/AuthGate';
import { ApiError } from '../../core/api/client';
import {
  approveExtension,
  getExtensions,
  installExtension,
  removeExtension,
  restoreBuiltinExtensions,
  updateExtension,
} from '../../core/api/extensions';
import { invalidateExtensionMutation } from '../../core/api/invalidate';
import { queryKeys } from '../../core/api/queryKeys';
import type { AvailableRepoEntry, InstalledExtension } from '../../core/api/types';
import { EmptyState } from '../../core/ui/EmptyState';
import { LoadingState } from '../../core/ui/LoadingState';
import { QueryErrorBanner } from '../../core/ui/QueryErrorBanner';
import { ExtensionFilterBar } from './ExtensionFilterBar';
import { ExtensionReposModal } from './ExtensionReposModal';
import { ExtensionSettingsModal } from './ExtensionSettingsModal';
import { ExtensionsTable, type ExtensionRow } from './ExtensionsTable';
import { ExtensionTrustModal, type TrustInspectionTarget } from './ExtensionTrustModal';

type ExtensionTab = 'review' | 'installed' | 'available' | 'all';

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

function parseTab(raw: string | null): ExtensionTab | null {
  if (raw === 'review' || raw === 'installed' || raw === 'available' || raw === 'all') {
    return raw;
  }
  return null;
}

function parsePositivePage(raw: string | null): number {
  const parsed = Number(raw);
  return Number.isInteger(parsed) && parsed >= 1 ? parsed : 1;
}

export function ExtensionsPage() {
  const auth = useAuth();
  const queryClient = useQueryClient();
  const { pushToast } = useToast();
  const [searchParams, setSearchParams] = useSearchParams();

  const urlTab = parseTab(searchParams.get('tab'));
  const urlQuery = searchParams.get('q') ?? '';
  const urlLang = searchParams.get('lang');
  const languageFilter = urlLang !== null ? urlLang : readPersistedLanguage();
  const repoFilter = searchParams.get('repo') ?? '';
  const ratingFilter = searchParams.get('rating') ?? '';
  const page = parsePositivePage(searchParams.get('page'));

  const [searchInput, setSearchInput] = useState(urlQuery);
  const debouncedSearch = useDebouncedValue(searchInput, SEARCH_DEBOUNCE_MS);
  const effectiveSearch = searchInput.length === 0 ? '' : debouncedSearch;

  const [reposOpen, setReposOpen] = useState(false);
  const [trustTarget, setTrustTarget] = useState<TrustInspectionTarget | null>(null);
  const [trustError, setTrustError] = useState<string | null>(null);
  const [settingsTarget, setSettingsTarget] = useState<InstalledExtension | null>(null);
  const [removeTarget, setRemoveTarget] = useState<InstalledExtension | null>(null);

  useEffect(() => {
    setSearchInput(urlQuery);
  }, [urlQuery]);

  useEffect(() => {
    if (debouncedSearch !== searchInput) {
      return;
    }
    const trimmed = debouncedSearch.trim();
    if (trimmed === urlQuery.trim()) {
      return;
    }
    const next = new URLSearchParams(searchParams);
    if (trimmed) {
      next.set('q', trimmed);
    } else {
      next.delete('q');
    }
    next.delete('page');
    setSearchParams(next, { replace: true });
  }, [debouncedSearch, searchInput, searchParams, setSearchParams, urlQuery]);

  const extensionsQuery = useQuery({
    queryKey: queryKeys.extensions,
    queryFn: ({ signal }) => getExtensions(signal),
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

  const resolvedSettingsTarget = useMemo<InstalledExtension | null>(() => {
    if (!settingsTarget) {
      return null;
    }
    return installedItems.find((item) => item.id === settingsTarget.id) ?? settingsTarget;
  }, [installedItems, settingsTarget]);

  const pendingReviewCount = useMemo(
    () => installedItems.filter((entry) => entry.status === 'pending_approval').length,
    [installedItems],
  );

  const defaultTab: ExtensionTab = installedItems.length > 0 ? 'installed' : 'available';
  const effectiveTab: ExtensionTab =
    urlTab === 'review' && pendingReviewCount === 0 ? defaultTab : (urlTab ?? defaultTab);

  useEffect(() => {
    if (!extensionsQuery.isSuccess || urlTab !== 'review' || pendingReviewCount > 0) {
      return;
    }
    const next = new URLSearchParams(searchParams);
    next.set('tab', defaultTab);
    next.delete('page');
    setSearchParams(next, { replace: true });
  }, [defaultTab, extensionsQuery.isSuccess, pendingReviewCount, searchParams, setSearchParams, urlTab]);

  useEffect(() => {
    if (!auth.effectiveAllowAdult && ratingFilter === 'adult') {
      const next = new URLSearchParams(searchParams);
      next.delete('rating');
      next.delete('page');
      setSearchParams(next, { replace: true });
    }
  }, [auth.effectiveAllowAdult, ratingFilter, searchParams, setSearchParams]);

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
    const normalizedQuery = effectiveSearch.trim().toLowerCase();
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
          ? sourceRepoId
            ? (repoNameById.get(sourceRepoId) ?? '')
            : ''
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
  }, [
    effectiveTab,
    allRows,
    effectiveSearch,
    languageFilter,
    ratingFilter,
    repoFilter,
    repoNameById,
  ]);

  const totalPages = Math.max(1, Math.ceil(filteredRows.length / PAGE_SIZE));
  const clampedPage = Math.min(page, totalPages);
  const startIndex = (clampedPage - 1) * PAGE_SIZE;
  const pageRows = filteredRows.slice(startIndex, startIndex + PAGE_SIZE);

  function updateParams(mutator: (params: URLSearchParams) => void) {
    const next = new URLSearchParams(searchParams);
    mutator(next);
    setSearchParams(next, { replace: true });
  }

  function handleLanguageChange(value: string) {
    writePersistedLanguage(value);
    updateParams((params) => {
      if (value) {
        params.set('lang', value);
      } else {
        params.delete('lang');
      }
      params.delete('page');
    });
  }

  const installMutation = useMutation({
    mutationFn: (entry: AvailableRepoEntry) =>
      installExtension({ repoId: entry.repoId, extensionId: entry.id }),
    onSuccess: async (installed) => {
      pushToast(`Installed "${installed.name}" — review to approve`, 'success');
      setTrustError(null);
      setTrustTarget({ kind: 'installed', extension: installed });
      await invalidateExtensionMutation(queryClient);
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
      await invalidateExtensionMutation(queryClient);
    },
    onError: (error) => {
      const message = error instanceof ApiError ? error.message : 'Approval failed.';
      setTrustError(message);
      pushToast(message, 'error');
      void invalidateExtensionMutation(queryClient);
    },
  });

  const toggleFlagMutation = useMutation({
    mutationFn: ({
      id,
      patch,
    }: {
      id: string;
      patch: { enabled?: boolean; showInDiscover?: boolean };
    }) => updateExtension(id, patch),
    onSuccess: async () => {
      await invalidateExtensionMutation(queryClient);
    },
    onError: (error) => {
      pushToast(
        error instanceof ApiError ? error.message : 'Unable to update extension.',
        'error',
      );
      void invalidateExtensionMutation(queryClient);
    },
  });

  const removeMutation = useMutation({
    mutationFn: (extension: InstalledExtension) => removeExtension(extension.id),
    onSuccess: async (_data, extension) => {
      pushToast(`Removed "${extension.name}"`, 'success');
      setRemoveTarget(null);
      setTrustTarget(null);
      await invalidateExtensionMutation(queryClient);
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
        count > 0
          ? `Restored ${count} built-in extension${count === 1 ? '' : 's'}`
          : 'All built-ins already installed',
        'success',
      );
      await invalidateExtensionMutation(queryClient);
    },
    onError: (error) => {
      pushToast(
        error instanceof ApiError ? error.message : 'Unable to restore built-in extensions.',
        'error',
      );
    },
  });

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

      <div
        className="scrollbar-none flex gap-2 overflow-x-auto border-b border-slate-800 pb-3"
        role="tablist"
        aria-label="Extension views"
      >
        {tabs.map((tab) => {
          const active = effectiveTab === tab.id;
          return (
            <button
              key={tab.id}
              type="button"
              role="tab"
              aria-selected={active}
              onClick={() =>
                updateParams((params) => {
                  params.set('tab', tab.id);
                  params.delete('page');
                })
              }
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

      <ExtensionFilterBar
        searchInput={searchInput}
        languageFilter={languageFilter}
        repoFilter={repoFilter}
        ratingFilter={ratingFilter}
        languageOptions={languageOptions}
        repoOptions={repoOptions}
        effectiveAllowAdult={auth.effectiveAllowAdult}
        onSearchChange={(value) => {
          setSearchInput(value);
          if (!value) {
            updateParams((params) => {
              params.delete('q');
              params.delete('page');
            });
          }
        }}
        onLanguageChange={handleLanguageChange}
        onRepoChange={(value) =>
          updateParams((params) => {
            if (value) {
              params.set('repo', value);
            } else {
              params.delete('repo');
            }
            params.delete('page');
          })
        }
        onRatingChange={(value) =>
          updateParams((params) => {
            if (value) {
              params.set('rating', value);
            } else {
              params.delete('rating');
            }
            params.delete('page');
          })
        }
      />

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
          title={
            effectiveTab === 'available' && repos.length === 0
              ? 'No repositories added'
              : 'No matching extensions'
          }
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
        <ExtensionsTable
          rows={pageRows}
          totalCount={filteredRows.length}
          page={clampedPage}
          totalPages={totalPages}
          pageSize={PAGE_SIZE}
          installPending={installMutation.isPending}
          togglePending={toggleFlagMutation.isPending}
          onPageChange={(nextPage) =>
            updateParams((params) => {
              if (nextPage <= 1) {
                params.delete('page');
              } else {
                params.set('page', String(nextPage));
              }
            })
          }
          onInspect={(target) => {
            setTrustError(null);
            setTrustTarget(target);
          }}
          onInstall={(entry) => installMutation.mutate(entry)}
          onToggleDiscover={(extension, nextChecked) =>
            toggleFlagMutation.mutate({
              id: extension.id,
              patch: { showInDiscover: nextChecked },
            })
          }
          onOpenSettings={(extension) => setSettingsTarget(extension)}
          onRemove={(extension) => setRemoveTarget(extension)}
        />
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
        key={resolvedSettingsTarget?.id ?? 'closed'}
        extension={resolvedSettingsTarget}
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
