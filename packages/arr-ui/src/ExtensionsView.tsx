import { useMutation, useQueryClient } from '@tanstack/react-query';
import { useEffect, useMemo, useState, type FormEvent, type ReactNode } from 'react';
import { AlertTriangle, RefreshCw, Search } from 'lucide-react';
import type { ArrExtensionBundle, ArrExtensionRepo } from './api';
import { ExtensionReposSection } from './ExtensionReposSection';
import { ExtensionSettingsModal } from './ExtensionSettingsModal';
import {
  bundleNeedsActionableReview,
  ExtensionsTable,
  trustBadge,
} from './ExtensionsTable';
import { ExtensionTrustModal } from './ExtensionTrustModal';
import { formatShortSha } from './http';
import { useBusyIds, useDebouncedValue } from './primitives/hooks';
import {
  arrQueryKeys,
  formatActionError,
  useArrApi,
  useArrExtensionRepos,
  useArrExtensions,
} from './queries';
import { SearchableSelect, type SearchableSelectOption } from './SearchableSelect';
import { useToast } from './Toast';
import { ErrorBanner } from './ui';

const EMPTY_EXTENSION_SETTINGS: Record<string, unknown> = {};
const EXTENSIONS_PAGE_SIZE = 50;
const SEARCH_DEBOUNCE_MS = 150;
const LANGUAGE_FILTER_STORAGE_KEY = 'arr-ui.extensions.languageFilter';

type BundleTab = 'review' | 'installed' | 'available' | 'all';

function readPersistedLanguageFilter(): string {
  try {
    return window.localStorage.getItem(LANGUAGE_FILTER_STORAGE_KEY) ?? '';
  } catch {
    return '';
  }
}

function writePersistedLanguageFilter(value: string): void {
  try {
    if (value) {
      window.localStorage.setItem(LANGUAGE_FILTER_STORAGE_KEY, value);
    } else {
      window.localStorage.removeItem(LANGUAGE_FILTER_STORAGE_KEY);
    }
  } catch {
    // Ignore storage errors in restricted environments.
  }
}

function matchesRatingFilter(contentRating: string | null | undefined, filter: string): boolean {
  if (!filter) return true;
  const normalized = (contentRating ?? '').trim().toLowerCase();
  if (filter === 'adult') {
    return (
      normalized === 'adult' ||
      normalized === 'nsfw' ||
      normalized === 'r18' ||
      normalized === '18+' ||
      normalized === 'explicit'
    );
  }
  return normalized === filter;
}

function bundleSortTier(bundle: ArrExtensionBundle): number {
  if (bundleNeedsActionableReview(bundle)) return 0;
  if (bundle.installed) return 1;
  return 2;
}

function mergeSyncedBundles(
  current: readonly ArrExtensionBundle[] | undefined,
  repoId: string,
  synced: readonly ArrExtensionBundle[],
): ArrExtensionBundle[] {
  const syncedById = new Map(synced.map((item) => [item.id, item]));
  const isPruned = (item: ArrExtensionBundle) =>
    item.repoId === repoId &&
    !item.installed &&
    item.trustStatus === 'pending_approval' &&
    !syncedById.has(item.id);
  const byId = new Map<string, ArrExtensionBundle>();
  for (const item of current ?? []) {
    if (!isPruned(item)) {
      byId.set(item.id, item);
    }
  }
  for (const item of synced) {
    byId.set(item.id, item);
  }
  return Array.from(byId.values());
}

export interface ArrExtensionsViewProps {
  runnerName: string;
  trustGateName: string;
  repoUrlPlaceholder?: string;
  emptyBundlesMessage?: ReactNode;
  awaitingReviewHint?: string;
  ecosystems?: readonly string[];
  defaultEcosystem?: string;
}

export function ArrExtensionsView({
  runnerName,
  trustGateName,
  repoUrlPlaceholder = 'https://example.org/extensions/index.json',
  emptyBundlesMessage = 'No extension bundles found. Add a repository to browse available bundles.',
  awaitingReviewHint,
  ecosystems,
  defaultEcosystem,
}: ArrExtensionsViewProps) {
  const api = useArrApi();
  const queryClient = useQueryClient();
  const toast = useToast();
  const hasEcosystems = Boolean(ecosystems && ecosystems.length > 0);
  const initialEcosystem = defaultEcosystem ?? ecosystems?.[0] ?? '';

  const reposQuery = useArrExtensionRepos();
  const extensionsQuery = useArrExtensions();

  const repos = useMemo(() => reposQuery.data ?? [], [reposQuery.data]);
  const extensions = useMemo(() => extensionsQuery.data ?? [], [extensionsQuery.data]);
  const loading = reposQuery.isFetching || extensionsQuery.isFetching;

  const [actionError, setActionError] = useState<string | null>(null);
  const [repoName, setRepoName] = useState('');
  const [repoUrl, setRepoUrl] = useState('');
  const [repoEcosystem, setRepoEcosystem] = useState(initialEcosystem);

  const [tabChoice, setTabChoice] = useState<BundleTab | null>(null);
  const [bundleQuery, setBundleQuery] = useState('');
  const [languageFilter, setLanguageFilter] = useState<string>(readPersistedLanguageFilter);
  const [repoFilter, setRepoFilter] = useState('');
  const [ratingFilter, setRatingFilter] = useState('');
  const [page, setPage] = useState(1);

  const debouncedQuery = useDebouncedValue(bundleQuery, SEARCH_DEBOUNCE_MS);

  const [reviewBundleId, setReviewBundleId] = useState<string | null>(null);
  const [trustError, setTrustError] = useState<{ bundleId: string; message: string } | null>(null);
  const [settingsBundleId, setSettingsBundleId] = useState<string | null>(null);
  const { addBusyId, removeBusyId, isBusy } = useBusyIds();

  const reviewBundle = useMemo(
    () =>
      reviewBundleId
        ? (extensions.find((item) => item.id === reviewBundleId) ?? null)
        : null,
    [extensions, reviewBundleId],
  );
  const settingsBundle = useMemo(
    () =>
      settingsBundleId
        ? (extensions.find((item) => item.id === settingsBundleId) ?? null)
        : null,
    [extensions, settingsBundleId],
  );

  const addRepoMutation = useMutation({
    mutationFn: (input: { name?: string; indexUrl: string; ecosystem?: string }) =>
      api.addExtensionRepo(input),
    onMutate: async () => {
      setActionError(null);
      await queryClient.cancelQueries({ queryKey: arrQueryKeys.extensionRepos });
    },
    onSuccess: async (created) => {
      queryClient.setQueryData<ArrExtensionRepo[]>(arrQueryKeys.extensionRepos, (current) => [
        ...(current ?? []).filter((item) => item.id !== created.id),
        created,
      ]);
      setRepoName('');
      setRepoUrl('');
      if (!created.syncError && (typeof created.synced !== 'number' || created.synced > 0)) {
        await queryClient.invalidateQueries({ queryKey: arrQueryKeys.extensions });
      }
      if (created.syncError) {
        toast.error(`Added "${created.name}", but sync failed: ${created.syncError}`);
      } else if (typeof created.synced === 'number') {
        toast.success(
          `Added "${created.name}" (${created.synced} extension${created.synced === 1 ? '' : 's'}).`,
        );
      } else {
        toast.success(
          created.ecosystem
            ? `Added ${created.ecosystem} repository "${created.name}".`
            : `Added repository "${created.name}".`,
        );
      }
    },
    onError: (caught) => {
      const message = formatActionError(caught, 'Failed to add repository.');
      setActionError(message);
      toast.error(message);
    },
  });

  const syncRepoMutation = useMutation({
    mutationFn: (repo: ArrExtensionRepo) => api.syncExtensionRepo(repo.id),
  });

  const deleteRepoMutation = useMutation({
    mutationFn: (repo: ArrExtensionRepo) => api.deleteExtensionRepo(repo.id),
  });

  const installMutation = useMutation({
    mutationFn: (bundle: ArrExtensionBundle) => api.installExtension(bundle.id),
  });

  const approveMutation = useMutation({
    mutationFn: (bundle: ArrExtensionBundle) => api.approveExtension(bundle.id, bundle.sha256),
  });

  const disableMutation = useMutation({
    mutationFn: (bundle: ArrExtensionBundle) => api.disableExtension(bundle.id),
  });

  async function handleSyncRepo(repo: ArrExtensionRepo) {
    addBusyId(repo.id);
    setActionError(null);
    const cancelPending = queryClient.cancelQueries({ queryKey: arrQueryKeys.extensions });
    try {
      const synced = await syncRepoMutation.mutateAsync(repo);
      await cancelPending;
      const current = queryClient.getQueryData<ArrExtensionBundle[]>(arrQueryKeys.extensions);
      if (current !== undefined) {
        const merged = mergeSyncedBundles(current, repo.id, synced);
        queryClient.setQueryData<ArrExtensionBundle[]>(arrQueryKeys.extensions, merged);
        setReviewBundleId((currentId) =>
          currentId && !merged.some((item) => item.id === currentId) ? null : currentId,
        );
        setTrustError((currentError) =>
          currentError && !merged.some((item) => item.id === currentError.bundleId)
            ? null
            : currentError,
        );
        setSettingsBundleId((currentId) =>
          currentId && !merged.some((item) => item.id === currentId) ? null : currentId,
        );
      } else {
        await queryClient.invalidateQueries({ queryKey: arrQueryKeys.extensions });
      }
      await queryClient.invalidateQueries({ queryKey: arrQueryKeys.extensionRepos });
      toast.success(
        `Synced "${repo.name}" (${synced.length} bundle${synced.length === 1 ? '' : 's'}).`,
      );
    } catch (caught) {
      const message = formatActionError(caught, 'Failed to sync repository.');
      setActionError(message);
      toast.error(message);
    } finally {
      removeBusyId(repo.id);
    }
  }

  async function handleDeleteRepo(repo: ArrExtensionRepo) {
    addBusyId(repo.id);
    setActionError(null);
    const cancelPending = Promise.all([
      queryClient.cancelQueries({ queryKey: arrQueryKeys.extensions }),
      queryClient.cancelQueries({ queryKey: arrQueryKeys.extensionRepos }),
    ]);
    try {
      await deleteRepoMutation.mutateAsync(repo);
      await cancelPending;
      queryClient.setQueryData<ArrExtensionRepo[]>(arrQueryKeys.extensionRepos, (current) =>
        (current ?? []).filter((item) => item.id !== repo.id),
      );
      const current = queryClient.getQueryData<ArrExtensionBundle[]>(arrQueryKeys.extensions);
      if (current !== undefined) {
        const remaining = current.filter((item) => item.repoId !== repo.id);
        queryClient.setQueryData<ArrExtensionBundle[]>(arrQueryKeys.extensions, remaining);
        setReviewBundleId((currentId) =>
          currentId && !remaining.some((item) => item.id === currentId) ? null : currentId,
        );
        setTrustError((currentError) =>
          currentError && !remaining.some((item) => item.id === currentError.bundleId)
            ? null
            : currentError,
        );
        setSettingsBundleId((currentId) =>
          currentId && !remaining.some((item) => item.id === currentId) ? null : currentId,
        );
      } else {
        await queryClient.invalidateQueries({ queryKey: arrQueryKeys.extensions });
      }
      setRepoFilter((currentFilter) => (currentFilter === repo.id ? '' : currentFilter));
      toast.success(`Removed repository "${repo.name}".`);
    } catch (caught) {
      const message = formatActionError(caught, 'Failed to remove repository.');
      setActionError(message);
      toast.error(message);
    } finally {
      removeBusyId(repo.id);
    }
  }

  async function handleInstall(bundle: ArrExtensionBundle) {
    addBusyId(bundle.id);
    setActionError(null);
    const cancelPending = queryClient.cancelQueries({ queryKey: arrQueryKeys.extensions });
    try {
      const installed = await installMutation.mutateAsync(bundle);
      await cancelPending;
      const current = queryClient.getQueryData<ArrExtensionBundle[]>(arrQueryKeys.extensions) ?? [];
      const exists = current.some((item) => item.id === bundle.id);
      if (exists) {
        queryClient.setQueryData<ArrExtensionBundle[]>(
          arrQueryKeys.extensions,
          current.map((item) => (item.id === bundle.id ? installed : item)),
        );
      }
      if (
        exists &&
        (installed.trustStatus === 'pending_approval' ||
          installed.trustStatus === 'digest_changed')
      ) {
        if (settingsBundleId !== null) {
          toast.info(
            `Installed "${installed.name}". Close Settings and select Review Trust Gate to approve.`,
          );
        } else {
          setReviewBundleId((currentId) =>
            currentId === null || currentId === bundle.id ? installed.id : currentId,
          );
        }
      } else if (exists) {
        toast.success(`Installed "${installed.name}".`);
      }
    } catch (caught) {
      const message = formatActionError(caught, 'Failed to install extension bundle.');
      setActionError(message);
      toast.error(message);
      await queryClient.invalidateQueries({ queryKey: arrQueryKeys.extensions });
    } finally {
      removeBusyId(bundle.id);
    }
  }

  async function handleApprove(bundle: ArrExtensionBundle) {
    addBusyId(bundle.id);
    const inReviewModal = reviewBundleId === bundle.id;
    if (inReviewModal) {
      setTrustError(null);
    } else {
      setActionError(null);
    }
    const cancelPending = queryClient.cancelQueries({ queryKey: arrQueryKeys.extensions });
    try {
      const updated = await approveMutation.mutateAsync(bundle);
      await cancelPending;
      const current = queryClient.getQueryData<ArrExtensionBundle[]>(arrQueryKeys.extensions);
      if (current !== undefined) {
        queryClient.setQueryData<ArrExtensionBundle[]>(
          arrQueryKeys.extensions,
          current.map((item) => (item.id === bundle.id ? updated : item)),
        );
      } else {
        await queryClient.invalidateQueries({ queryKey: arrQueryKeys.extensions });
      }
      setReviewBundleId((currentId) => (currentId === bundle.id ? null : currentId));
      setTrustError((currentError) => (currentError?.bundleId === bundle.id ? null : currentError));
      toast.success(`Approved "${bundle.name}" (${formatShortSha(bundle.sha256)}).`);
    } catch (caught) {
      const message = formatActionError(caught, 'Failed to approve extension.');
      if (inReviewModal) {
        setTrustError({ bundleId: bundle.id, message });
      } else {
        setActionError(message);
        toast.error(message);
      }
      await queryClient.invalidateQueries({ queryKey: arrQueryKeys.extensions });
    } finally {
      removeBusyId(bundle.id);
    }
  }

  async function handleDisable(bundle: ArrExtensionBundle) {
    addBusyId(bundle.id);
    const inReviewModal = reviewBundleId === bundle.id;
    if (inReviewModal) {
      setTrustError(null);
    } else {
      setActionError(null);
    }
    const cancelPending = queryClient.cancelQueries({ queryKey: arrQueryKeys.extensions });
    try {
      const updated = await disableMutation.mutateAsync(bundle);
      await cancelPending;
      const current = queryClient.getQueryData<ArrExtensionBundle[]>(arrQueryKeys.extensions);
      if (current !== undefined) {
        queryClient.setQueryData<ArrExtensionBundle[]>(
          arrQueryKeys.extensions,
          current.map((item) => (item.id === bundle.id ? updated : item)),
        );
      } else {
        await queryClient.invalidateQueries({ queryKey: arrQueryKeys.extensions });
      }
      setReviewBundleId((currentId) => (currentId === bundle.id ? null : currentId));
      setTrustError((currentError) => (currentError?.bundleId === bundle.id ? null : currentError));
      toast.success(`Disabled "${bundle.name}".`);
    } catch (caught) {
      const message = formatActionError(caught, 'Failed to disable extension.');
      if (inReviewModal) {
        setTrustError({ bundleId: bundle.id, message });
      } else {
        setActionError(message);
        toast.error(message);
      }
      await queryClient.invalidateQueries({ queryKey: arrQueryKeys.extensions });
    } finally {
      removeBusyId(bundle.id);
    }
  }

  const saveSettingsMutation = useMutation({
    mutationFn: ({
      bundle,
      updates,
    }: {
      bundle: ArrExtensionBundle;
      updates: Record<string, unknown>;
    }) => api.updateExtensionSettings(bundle.id, updates),
    onMutate: async () => {
      await queryClient.cancelQueries({ queryKey: arrQueryKeys.extensions });
    },
    onSuccess: (updated, { bundle }) => {
      queryClient.setQueryData<ArrExtensionBundle[]>(arrQueryKeys.extensions, (current) =>
        (current ?? []).map((item) => (item.id === bundle.id ? updated : item)),
      );
      setActionError(null);
      setSettingsBundleId((currentId) => (currentId === bundle.id ? null : currentId));
      toast.success(`Saved settings for "${bundle.name}".`);
    },
  });

  function handleLanguageFilterChange(value: string) {
    setLanguageFilter(value);
    writePersistedLanguageFilter(value);
  }

  async function handleAddRepo(event: FormEvent<HTMLFormElement>): Promise<boolean> {
    event.preventDefault();
    if (addRepoMutation.isPending || !repoUrl.trim()) return false;
    const input: { name?: string; indexUrl: string; ecosystem?: string } = {
      name: repoName.trim() || undefined,
      indexUrl: repoUrl.trim(),
    };
    if (hasEcosystems && repoEcosystem) {
      input.ecosystem = repoEcosystem;
    }
    try {
      await addRepoMutation.mutateAsync(input);
      return true;
    } catch {
      return false;
    }
  }

  async function handleSaveSettings(bundle: ArrExtensionBundle, updates: Record<string, unknown>) {
    try {
      await saveSettingsMutation.mutateAsync({ bundle, updates });
    } catch (caught) {
      throw new Error(formatActionError(caught, 'Failed to save extension settings.'));
    }
  }

  const awaitingReview = useMemo(
    () => extensions.filter(bundleNeedsActionableReview),
    [extensions],
  );
  const installedCount = useMemo(
    () => extensions.filter((bundle) => bundle.installed).length,
    [extensions],
  );
  const availableCount = extensions.length - installedCount;

  const defaultTab: BundleTab = installedCount > 0 ? 'installed' : 'available';
  const effectiveTab: BundleTab =
    tabChoice === null || (tabChoice === 'review' && awaitingReview.length === 0)
      ? defaultTab
      : tabChoice;

  useEffect(() => {
    setPage(1);
  }, [effectiveTab, debouncedQuery, languageFilter, repoFilter, ratingFilter]);

  const languageOptions = useMemo<SearchableSelectOption[]>(() => {
    const unique = new Set<string>();
    for (const bundle of extensions) {
      for (const language of bundle.languages ?? []) {
        if (language.trim()) unique.add(language.trim());
      }
    }
    return [
      { value: '', label: 'All languages' },
      ...Array.from(unique)
        .sort((left, right) => left.localeCompare(right))
        .map((language) => ({ value: language, label: language })),
    ];
  }, [extensions]);

  const repoOptions = useMemo<SearchableSelectOption[]>(
    () => [
      { value: '', label: 'All repositories' },
      ...repos.map((repo) => ({
        value: repo.id,
        label: repo.name,
        description: repo.ecosystem,
      })),
    ],
    [repos],
  );

  const ratingOptions: SearchableSelectOption[] = [
    { value: '', label: 'All ratings' },
    { value: 'safe', label: 'Safe' },
    { value: 'suggestive', label: 'Suggestive' },
    { value: 'adult', label: 'Adult / NSFW' },
  ];

  const normalizedQuery = debouncedQuery.trim().toLowerCase();

  const filteredExtensions = useMemo(
    () =>
      [...extensions]
        .filter((bundle) => {
          if (effectiveTab === 'review' && !bundleNeedsActionableReview(bundle)) {
            return false;
          }
          if (effectiveTab === 'installed' && !bundle.installed) {
            return false;
          }
          if (effectiveTab === 'available' && bundle.installed) {
            return false;
          }
          if (repoFilter && bundle.repoId !== repoFilter) {
            return false;
          }
          if (
            languageFilter &&
            !(bundle.languages ?? []).some(
              (lang) => lang.toLowerCase() === languageFilter.toLowerCase(),
            )
          ) {
            return false;
          }
          if (!matchesRatingFilter(bundle.contentRating, ratingFilter)) {
            return false;
          }
          if (!normalizedQuery) {
            return true;
          }
          const haystack = [
            bundle.name,
            bundle.id,
            bundle.ecosystem ?? '',
            ...(bundle.languages ?? []),
          ]
            .join(' ')
            .toLowerCase();
          return haystack.includes(normalizedQuery);
        })
        .sort((left, right) => {
          const tierDiff = bundleSortTier(left) - bundleSortTier(right);
          if (tierDiff !== 0) return tierDiff;
          return left.name.localeCompare(right.name);
        }),
    [effectiveTab, extensions, languageFilter, normalizedQuery, ratingFilter, repoFilter],
  );

  const totalPages = Math.max(1, Math.ceil(filteredExtensions.length / EXTENSIONS_PAGE_SIZE));
  const currentPage = Math.min(page, totalPages);
  const startIndex = (currentPage - 1) * EXTENSIONS_PAGE_SIZE;
  const pageItems = filteredExtensions.slice(startIndex, startIndex + EXTENSIONS_PAGE_SIZE);

  const loadError = reposQuery.error ?? extensionsQuery.error;
  const error =
    actionError ?? (loadError ? formatActionError(loadError, 'Failed to load extensions.') : null);

  return (
    <div className="space-y-5">
      <div className="flex items-center justify-between gap-3">
        <h1 className="text-2xl font-semibold tracking-tight text-white">Extensions</h1>
        <button
          type="button"
          onClick={() => {
            setActionError(null);
            void Promise.all([reposQuery.refetch(), extensionsQuery.refetch()]);
          }}
          disabled={loading}
          className="inline-flex items-center gap-2 rounded-lg border border-[#232B40] bg-[#111520] px-3 py-2 text-xs font-medium text-slate-200 transition hover:bg-[#192033] disabled:opacity-50"
        >
          <RefreshCw className={`h-3.5 w-3.5 ${loading ? 'animate-spin' : ''}`} />
          Refresh
        </button>
      </div>

      {error ? <ErrorBanner message={error} /> : null}

      {awaitingReview.length > 0 ? (
        <div className="flex items-start gap-3 rounded-xl border border-amber-500/40 bg-amber-500/10 p-3.5 text-sm text-amber-200">
          <AlertTriangle className="mt-0.5 h-4 w-4 shrink-0" />
          <div className="flex flex-1 flex-wrap items-center justify-between gap-2">
            <div>
              <p className="font-medium">
                {awaitingReview.length} extension bundle{awaitingReview.length === 1 ? '' : 's'}{' '}
                require Trust Gate approval
              </p>
              <p className="mt-0.5 text-xs text-amber-200/80">
                {awaitingReviewHint ??
                  `Bundles cannot execute inside ${runnerName} until you verify their SHA-256 digest.`}
              </p>
            </div>
            <button
              type="button"
              onClick={() => setTabChoice('review')}
              className="rounded-lg bg-amber-500 px-3 py-1.5 text-xs font-semibold text-slate-950 transition hover:bg-amber-400"
            >
              Review ({awaitingReview.length})
            </button>
          </div>
        </div>
      ) : null}

      <ExtensionReposSection
        repos={repos}
        repoName={repoName}
        repoUrl={repoUrl}
        repoEcosystem={repoEcosystem}
        addingRepo={addRepoMutation.isPending}
        repoUrlPlaceholder={repoUrlPlaceholder}
        hasEcosystems={hasEcosystems}
        ecosystems={ecosystems}
        isBusy={isBusy}
        onRepoNameChange={setRepoName}
        onRepoUrlChange={setRepoUrl}
        onRepoEcosystemChange={setRepoEcosystem}
        onAddRepo={handleAddRepo}
        onSyncRepo={(repo) => void handleSyncRepo(repo)}
        onDeleteRepo={(repo) => void handleDeleteRepo(repo)}
      />

      <section className="overflow-hidden rounded-xl border border-[#1F2638] bg-[#111520]">
        <div
          role="tablist"
          aria-label="Extension categories"
          className="flex flex-wrap items-center gap-1 border-b border-[#1F2638] px-4"
        >
          {(
            [
              ...(awaitingReview.length > 0
                ? [{ id: 'review' as const, label: 'Review', count: awaitingReview.length }]
                : []),
              { id: 'installed' as const, label: 'Installed', count: installedCount },
              { id: 'available' as const, label: 'Available', count: availableCount },
              { id: 'all' as const, label: 'All', count: extensions.length },
            ] as const
          ).map((tab) => {
            const selected = effectiveTab === tab.id;
            return (
              <button
                key={tab.id}
                type="button"
                role="tab"
                aria-selected={selected}
                onClick={() => setTabChoice(tab.id)}
                className={`-mb-px inline-flex items-center gap-1.5 border-b-2 px-3 py-2.5 text-sm font-medium transition ${
                  selected
                    ? 'border-[var(--arr-accent-500)] text-[var(--arr-accent-text)]'
                    : 'border-transparent text-slate-400 hover:text-slate-200'
                }`}
              >
                <span>{tab.label}</span>
                <span className="rounded-full bg-[#192033] px-1.5 py-0.5 text-[11px] leading-none text-slate-300 tabular-nums">
                  {tab.count}
                </span>
              </button>
            );
          })}
        </div>

        <div className="flex flex-col gap-2.5 border-b border-[#1F2638] p-3.5 lg:flex-row lg:items-center">
          <div className="relative flex-1">
            <Search className="pointer-events-none absolute top-1/2 left-3 h-4 w-4 -translate-y-1/2 text-slate-500" />
            <input
              type="search"
              aria-label="Filter extensions"
              value={bundleQuery}
              onChange={(event) => setBundleQuery(event.target.value)}
              placeholder="Search extensions…"
              className="w-full rounded-lg border border-[#263049] bg-[#0B0D14] py-2 pr-3 pl-9 text-sm text-white placeholder-slate-500 focus:border-[var(--arr-accent-border)] focus:outline-none"
            />
          </div>

          <SearchableSelect
            ariaLabel="Language filter"
            options={languageOptions}
            value={languageFilter}
            onChange={handleLanguageFilterChange}
            placeholder="All languages"
            searchPlaceholder="Search languages…"
            clearable
            clearLabel="Clear language filter"
            className="w-full lg:w-44"
          />

          <SearchableSelect
            ariaLabel="Repository filter"
            options={repoOptions}
            value={repoFilter}
            onChange={setRepoFilter}
            placeholder="All repositories"
            searchPlaceholder="Search repositories…"
            clearable
            clearLabel="Clear repository filter"
            className="w-full lg:w-48"
          />

          <SearchableSelect
            ariaLabel="Rating filter"
            options={ratingOptions}
            value={ratingFilter}
            onChange={setRatingFilter}
            placeholder="All ratings"
            searchPlaceholder="Filter ratings…"
            clearable
            clearLabel="Clear rating filter"
            className="w-full lg:w-40"
          />
        </div>

        <ExtensionsTable
          totalExtensions={extensions.length}
          filteredCount={filteredExtensions.length}
          pageItems={pageItems}
          startIndex={startIndex}
          currentPage={currentPage}
          totalPages={totalPages}
          emptyBundlesMessage={emptyBundlesMessage}
          isBusy={isBusy}
          onInstall={(bundle) => void handleInstall(bundle)}
          onReview={(bundle) => {
            setTrustError(null);
            setReviewBundleId(bundle.id);
          }}
          onSettings={(bundle) => setSettingsBundleId(bundle.id)}
          onDisable={(bundle) => void handleDisable(bundle)}
          onPreviousPage={() => setPage((current) => Math.max(1, current - 1))}
          onNextPage={() => setPage((current) => Math.min(totalPages, current + 1))}
        />
      </section>

      {reviewBundle ? (
        <ExtensionTrustModal
          bundle={reviewBundle}
          trustGateName={trustGateName}
          statusLabel={trustBadge(reviewBundle).label}
          hasEcosystems={hasEcosystems}
          busy={isBusy(reviewBundle.id)}
          error={trustError?.bundleId === reviewBundle.id ? trustError.message : null}
          onApprove={(target) => void handleApprove(target)}
          onDisable={(target) => void handleDisable(target)}
          onClose={() => {
            setTrustError(null);
            setReviewBundleId(null);
          }}
        />
      ) : null}

      {settingsBundle ? (
        <ExtensionSettingsModal
          key={settingsBundle.id}
          extensionName={settingsBundle.name}
          settings={settingsBundle.settings ?? EMPTY_EXTENSION_SETTINGS}
          saving={saveSettingsMutation.isPending}
          onSave={(updates) => handleSaveSettings(settingsBundle, updates)}
          onClose={() => setSettingsBundleId(null)}
        />
      ) : null}
    </div>
  );
}
