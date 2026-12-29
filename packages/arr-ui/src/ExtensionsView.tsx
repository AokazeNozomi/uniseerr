import {
  useCallback,
  useEffect,
  useMemo,
  useRef,
  useState,
  type FormEvent,
  type ReactNode,
} from 'react';
import {
  AlertTriangle,
  ChevronLeft,
  ChevronRight,
  RefreshCw,
  Search,
  Settings,
  ShieldAlert,
  ShieldCheck,
} from 'lucide-react';
import type {
  ArrExtensionBundle,
  ArrExtensionRepo,
  ArrExtensionTrustStatus,
  ArrExtensionsApi,
} from './api';
import { isAbortError, useBusyIds, useDebouncedValue, useLatestRequest } from './async';
import { ExtensionReposSection } from './ExtensionReposSection';
import { ExtensionSettingsModal } from './ExtensionSettingsModal';
import { ExtensionTrustModal } from './ExtensionTrustModal';
import { ApiError, formatShortSha, normalizeVersion } from './http';
import { SearchableSelect, type SearchableSelectOption } from './SearchableSelect';
import { useToast } from './Toast';
import { Badge, ErrorBanner, type BadgeTone } from './ui';

export type {
  ArrExtensionBundle,
  ArrExtensionRepo,
  ArrExtensionTrustStatus,
  ArrExtensionsApi,
};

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

function trustBadge(bundle: Pick<ArrExtensionBundle, 'trustStatus' | 'installed'>): {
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

function contentRatingTone(contentRating: string): BadgeTone {
  const normalized = contentRating.trim().toLowerCase();
  if (normalized === 'safe') return 'sky';
  if (normalized === 'nsfw' || normalized === 'adult') return 'rose';
  return 'amber';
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

function formatLanguageSummary(languages: readonly string[]): string {
  if (languages.length <= 3) {
    return languages.join(', ');
  }
  return `${languages.slice(0, 3).join(', ')} +${languages.length - 3}`;
}

function bundleNeedsActionableReview(bundle: ArrExtensionBundle): boolean {
  return (
    bundle.trustStatus === 'digest_changed' ||
    (bundle.installed && bundle.trustStatus === 'pending_approval')
  );
}

function bundleSortTier(bundle: ArrExtensionBundle): number {
  if (bundleNeedsActionableReview(bundle)) return 0;
  if (bundle.installed) return 1;
  return 2;
}

export interface ArrExtensionsViewProps {
  api: ArrExtensionsApi;
  runnerName: string;
  trustGateName: string;
  subtitle?: ReactNode;
  repoUrlPlaceholder?: string;
  emptyBundlesMessage?: ReactNode;
  awaitingReviewHint?: string;
  ecosystems?: readonly string[];
  defaultEcosystem?: string;
}

export function ArrExtensionsView({
  api,
  runnerName,
  trustGateName,
  repoUrlPlaceholder = 'https://example.org/extensions/index.json',
  emptyBundlesMessage = 'No extension bundles found. Add a repository to browse available bundles.',
  awaitingReviewHint,
  ecosystems,
  defaultEcosystem,
}: ArrExtensionsViewProps) {
  const toast = useToast();
  const hasEcosystems = Boolean(ecosystems && ecosystems.length > 0);
  const initialEcosystem = defaultEcosystem ?? ecosystems?.[0] ?? '';

  const [repos, setRepos] = useState<ArrExtensionRepo[]>([]);
  const [extensions, setExtensions] = useState<ArrExtensionBundle[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);

  const [repoName, setRepoName] = useState('');
  const [repoUrl, setRepoUrl] = useState('');
  const [repoEcosystem, setRepoEcosystem] = useState(initialEcosystem);
  const [addingRepo, setAddingRepo] = useState(false);

  const [activeTab, setActiveTab] = useState<BundleTab>('available');
  const [bundleQuery, setBundleQuery] = useState('');
  const [languageFilter, setLanguageFilter] = useState<string>(readPersistedLanguageFilter);
  const [repoFilter, setRepoFilter] = useState('');
  const [ratingFilter, setRatingFilter] = useState('');
  const [page, setPage] = useState(1);

  const debouncedQuery = useDebouncedValue(bundleQuery, SEARCH_DEBOUNCE_MS);

  const [reviewBundle, setReviewBundle] = useState<ArrExtensionBundle | null>(null);
  const [trustError, setTrustError] = useState<string | null>(null);
  const [settingsBundle, setSettingsBundle] = useState<ArrExtensionBundle | null>(null);
  const [savingSettings, setSavingSettings] = useState(false);
  const { addBusyId, removeBusyId, isBusy } = useBusyIds();
  const loadRequest = useLatestRequest();
  const extensionsRef = useRef<ArrExtensionBundle[]>([]);
  const extensionsSyncSeqRef = useRef(0);
  const mountedRef = useRef(true);
  const reviewBundleRef = useRef<ArrExtensionBundle | null>(null);
  const reviewBundleIdRef = useRef<string | null>(null);
  const settingsBundleRef = useRef<ArrExtensionBundle | null>(null);
  const initializedTabRef = useRef(false);

  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
    };
  }, []);

  useEffect(() => {
    extensionsRef.current = extensions;
  }, [extensions]);

  useEffect(() => {
    const nextId = reviewBundle?.id ?? null;
    reviewBundleRef.current = reviewBundle;
    if (reviewBundleIdRef.current !== nextId) {
      reviewBundleIdRef.current = nextId;
      setTrustError(null);
    }
  }, [reviewBundle]);

  useEffect(() => {
    settingsBundleRef.current = settingsBundle;
  }, [settingsBundle]);

  const loadExtensions = useCallback(async () => {
    const handle = loadRequest.begin();
    setLoading(true);
    setError(null);
    try {
      const [repoItems, bundleItems] = await Promise.all([
        api.getExtensionRepos(),
        api.getExtensions(),
      ]);
      if (!handle.isCurrent()) return;
      extensionsSyncSeqRef.current += 1;
      extensionsRef.current = bundleItems;
      setRepos(repoItems);
      setExtensions(bundleItems);
      if (!initializedTabRef.current) {
        initializedTabRef.current = true;
        const hasInstalled = bundleItems.some((bundle) => bundle.installed);
        setActiveTab(hasInstalled ? 'installed' : 'available');
      }
    } catch (caught) {
      if (!handle.isCurrent() || isAbortError(caught)) return;
      setError(caught instanceof ApiError ? caught.message : 'Failed to load extensions.');
    } finally {
      if (handle.isCurrent()) {
        setLoading(false);
      }
    }
  }, [api, loadRequest]);

  useEffect(() => {
    void loadExtensions();
  }, [loadExtensions]);

  function handleLanguageFilterChange(value: string) {
    setLanguageFilter(value);
    writePersistedLanguageFilter(value);
  }

  async function handleAddRepo(event: FormEvent<HTMLFormElement>): Promise<boolean> {
    event.preventDefault();
    if (addingRepo) return false;
    if (!repoUrl.trim()) return false;
    setAddingRepo(true);
    setError(null);
    try {
      const input: { name?: string; indexUrl: string; ecosystem?: string } = {
        name: repoName.trim() || undefined,
        indexUrl: repoUrl.trim(),
      };
      if (hasEcosystems && repoEcosystem) {
        input.ecosystem = repoEcosystem;
      }
      const created = await api.addExtensionRepo(input);
      setRepos((current) => [
        ...current.filter((item) => item.id !== created.id),
        created,
      ]);
      setRepoName('');
      setRepoUrl('');
      if (!created.syncError && (typeof created.synced !== 'number' || created.synced > 0)) {
        const seq = ++extensionsSyncSeqRef.current;
        try {
          const latest = await api.getExtensions();
          if (mountedRef.current && extensionsSyncSeqRef.current === seq) {
            extensionsRef.current = latest;
            setExtensions(latest);
          }
        } catch {
          // Keep the added repo visible even if refreshing bundles fails.
        }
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
      return true;
    } catch (caught) {
      const message = caught instanceof ApiError ? caught.message : 'Failed to add repository.';
      setError(message);
      toast.error(message);
      return false;
    } finally {
      setAddingRepo(false);
    }
  }

  async function handleSyncRepo(repo: ArrExtensionRepo) {
    addBusyId(repo.id);
    setError(null);
    try {
      const synced = await api.syncExtensionRepo(repo.id);
      extensionsSyncSeqRef.current += 1;
      const syncedById = new Map(synced.map((item) => [item.id, item]));
      const isPruned = (item: ArrExtensionBundle) =>
        item.repoId === repo.id &&
        !item.installed &&
        item.trustStatus === 'pending_approval' &&
        !syncedById.has(item.id);
      setExtensions((current) => {
        const next = current.filter((item) => !isPruned(item));
        const byId = new Map(next.map((item) => [item.id, item]));
        for (const item of synced) {
          byId.set(item.id, item);
        }
        return Array.from(byId.values());
      });
      if (api.getExtensionRepos) {
        try {
          setRepos(await api.getExtensionRepos());
        } catch {
          // Keep current repos list if metadata refresh fails after a successful sync.
        }
      }
      if (reviewBundleRef.current && isPruned(reviewBundleRef.current)) {
        reviewBundleRef.current = null;
        setTrustError(null);
      }
      if (settingsBundleRef.current && isPruned(settingsBundleRef.current)) {
        settingsBundleRef.current = null;
      }
      setReviewBundle((current) =>
        !current || isPruned(current) ? null : (syncedById.get(current.id) ?? current),
      );
      setSettingsBundle((current) =>
        !current || isPruned(current) ? null : (syncedById.get(current.id) ?? current),
      );
      toast.success(
        `Synced "${repo.name}" (${synced.length} bundle${synced.length === 1 ? '' : 's'}).`,
      );
    } catch (caught) {
      const message = caught instanceof ApiError ? caught.message : 'Failed to sync repository.';
      setError(message);
      toast.error(message);
    } finally {
      removeBusyId(repo.id);
    }
  }

  async function handleDeleteRepo(repo: ArrExtensionRepo) {
    addBusyId(repo.id);
    setError(null);
    try {
      await api.deleteExtensionRepo(repo.id);
      extensionsSyncSeqRef.current += 1;
      extensionsRef.current = extensionsRef.current.filter((item) => item.repoId !== repo.id);
      setRepos((current) => current.filter((item) => item.id !== repo.id));
      setExtensions((current) => current.filter((item) => item.repoId !== repo.id));
      if (repoFilter === repo.id) {
        setRepoFilter('');
      }
      if (reviewBundleRef.current?.repoId === repo.id) {
        reviewBundleRef.current = null;
        setTrustError(null);
      }
      if (settingsBundleRef.current?.repoId === repo.id) {
        settingsBundleRef.current = null;
      }
      setReviewBundle((current) => (current?.repoId === repo.id ? null : current));
      setSettingsBundle((current) => (current?.repoId === repo.id ? null : current));
      toast.success(`Removed repository "${repo.name}".`);
    } catch (caught) {
      const message = caught instanceof ApiError ? caught.message : 'Failed to remove repository.';
      setError(message);
      toast.error(message);
    } finally {
      removeBusyId(repo.id);
    }
  }

  const refreshExtensionsAfterError = useCallback(
    async (fallback?: { bundleId: string; message: string }) => {
      const seq = ++extensionsSyncSeqRef.current;
      try {
        const latest = await api.getExtensions();
        if (!mountedRef.current || extensionsSyncSeqRef.current !== seq) {
          return;
        }
        const latestById = new Map(latest.map((item) => [item.id, item]));
        extensionsRef.current = latest;
        setExtensions(latest);
        const openReview = reviewBundleRef.current;
        if (openReview && !latestById.has(openReview.id)) {
          reviewBundleRef.current = null;
          if (fallback && openReview.id === fallback.bundleId) {
            setError(fallback.message);
            toast.error(fallback.message);
          }
        }
        setReviewBundle((current) => {
          if (!current) return null;
          return latestById.get(current.id) ?? null;
        });
      } catch {
        // Keep the surfaced action error if background refresh also fails.
      }
    },
    [api, toast],
  );

  async function handleInstall(bundle: ArrExtensionBundle) {
    addBusyId(bundle.id);
    setError(null);
    try {
      const installed = await api.installExtension(bundle.id);
      const stillExists = extensionsRef.current.some((item) => item.id === bundle.id);
      setExtensions((current) =>
        current.map((item) => (item.id === bundle.id ? installed : item)),
      );
      extensionsSyncSeqRef.current += 1;
      if (
        stillExists &&
        (installed.trustStatus === 'pending_approval' ||
          installed.trustStatus === 'digest_changed')
      ) {
        if (settingsBundleRef.current !== null) {
          toast.info(
            `Installed "${installed.name}". Close Settings and select Review Trust Gate to approve.`,
          );
        } else {
          setReviewBundle((current) =>
            current === null || current.id === bundle.id ? installed : current,
          );
        }
      } else if (stillExists) {
        toast.success(`Installed "${installed.name}".`);
      }
    } catch (caught) {
      const message =
        caught instanceof ApiError ? caught.message : 'Failed to install extension bundle.';
      setError(message);
      toast.error(message);
      void refreshExtensionsAfterError();
    } finally {
      removeBusyId(bundle.id);
    }
  }

  async function handleApprove(bundle: ArrExtensionBundle) {
    addBusyId(bundle.id);
    if (reviewBundleRef.current?.id === bundle.id) {
      setTrustError(null);
    } else {
      setError(null);
    }
    try {
      const updated = await api.approveExtension(bundle.id, bundle.sha256);
      extensionsSyncSeqRef.current += 1;
      setExtensions((current) =>
        current.map((item) => (item.id === bundle.id ? updated : item)),
      );
      if (reviewBundleRef.current?.id === bundle.id) {
        reviewBundleRef.current = null;
        setTrustError(null);
      }
      setReviewBundle((current) => (current?.id === bundle.id ? null : current));
      toast.success(`Approved "${bundle.name}" (${formatShortSha(bundle.sha256)}).`);
    } catch (caught) {
      const message = caught instanceof ApiError ? caught.message : 'Failed to approve extension.';
      if (reviewBundleRef.current?.id === bundle.id) {
        setTrustError(message);
        void refreshExtensionsAfterError({ bundleId: bundle.id, message });
      } else {
        setError(message);
        toast.error(message);
        void refreshExtensionsAfterError();
      }
    } finally {
      removeBusyId(bundle.id);
    }
  }

  async function handleDisable(bundle: ArrExtensionBundle) {
    addBusyId(bundle.id);
    if (reviewBundleRef.current?.id === bundle.id) {
      setTrustError(null);
    } else {
      setError(null);
    }
    try {
      const updated = await api.disableExtension(bundle.id);
      extensionsSyncSeqRef.current += 1;
      setExtensions((current) =>
        current.map((item) => (item.id === bundle.id ? updated : item)),
      );
      if (reviewBundleRef.current?.id === bundle.id) {
        reviewBundleRef.current = null;
        setTrustError(null);
      }
      setReviewBundle((current) => (current?.id === bundle.id ? null : current));
      toast.success(`Disabled "${bundle.name}".`);
    } catch (caught) {
      const message = caught instanceof ApiError ? caught.message : 'Failed to disable extension.';
      if (reviewBundleRef.current?.id === bundle.id) {
        setTrustError(message);
        void refreshExtensionsAfterError({ bundleId: bundle.id, message });
      } else {
        setError(message);
        toast.error(message);
        void refreshExtensionsAfterError();
      }
    } finally {
      removeBusyId(bundle.id);
    }
  }

  async function handleSaveSettings(bundle: ArrExtensionBundle, updates: Record<string, unknown>) {
    setSavingSettings(true);
    try {
      const updated = await api.updateExtensionSettings(bundle.id, updates);
      extensionsSyncSeqRef.current += 1;
      setExtensions((current) =>
        current.map((item) => (item.id === bundle.id ? updated : item)),
      );
      setError(null);
      if (settingsBundleRef.current?.id === bundle.id) {
        settingsBundleRef.current = null;
      }
      setSettingsBundle((current) => (current?.id === bundle.id ? null : current));
      toast.success(`Saved settings for "${bundle.name}".`);
    } catch (caught) {
      const message =
        caught instanceof ApiError ? caught.message : 'Failed to save extension settings.';
      throw new Error(message);
    } finally {
      setSavingSettings(false);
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

  const effectiveTab: BundleTab =
    activeTab === 'review' && awaitingReview.length === 0
      ? installedCount > 0
        ? 'installed'
        : 'available'
      : activeTab;

  useEffect(() => {
    if (initializedTabRef.current && activeTab === 'review' && awaitingReview.length === 0) {
      setActiveTab(installedCount > 0 ? 'installed' : 'available');
    }
  }, [activeTab, awaitingReview.length, installedCount]);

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

  return (
    <div className="space-y-5">
      <div className="flex items-center justify-between gap-3">
        <h1 className="text-2xl font-semibold tracking-tight text-white">Extensions</h1>
        <button
          type="button"
          onClick={() => void loadExtensions()}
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
              onClick={() => setActiveTab('review')}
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
        addingRepo={addingRepo}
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
                onClick={() => setActiveTab(tab.id)}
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

        {extensions.length === 0 ? (
          <p className="px-4 py-10 text-center text-xs text-slate-500">{emptyBundlesMessage}</p>
        ) : filteredExtensions.length === 0 ? (
          <p className="px-4 py-10 text-center text-xs text-slate-500">
            No extension bundles match your current filter.
          </p>
        ) : (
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
                                onClick={() => void handleInstall(bundle)}
                                className="rounded-lg bg-[var(--arr-accent-btn-bg)] px-2.5 py-1 text-xs font-semibold text-[var(--arr-accent-btn-fg)] transition hover:bg-[var(--arr-accent-btn-hover)] disabled:opacity-50"
                              >
                                Install
                              </button>
                            ) : null}

                            {showReviewButton ? (
                              <button
                                type="button"
                                onClick={() => {
                                  reviewBundleRef.current = bundle;
                                  setTrustError(null);
                                  setReviewBundle(bundle);
                                }}
                                className="rounded-lg bg-amber-500 px-2.5 py-1 text-xs font-semibold text-slate-950 transition hover:bg-amber-400"
                              >
                                Review Trust Gate
                              </button>
                            ) : null}

                            {bundle.trustStatus === 'approved' ||
                            bundle.trustStatus === 'disabled' ? (
                              <button
                                type="button"
                                onClick={() => {
                                  reviewBundleRef.current = bundle;
                                  setTrustError(null);
                                  setReviewBundle(bundle);
                                }}
                                className="rounded-lg border border-[#263049] bg-[#141926] px-2.5 py-1 text-xs font-medium text-slate-200 transition hover:bg-[#1C2336]"
                              >
                                Inspect
                              </button>
                            ) : null}

                            {showSettingsButton ? (
                              <button
                                type="button"
                                onClick={() => {
                                  settingsBundleRef.current = bundle;
                                  setSettingsBundle(bundle);
                                }}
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
                                onClick={() => void handleDisable(bundle)}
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
                Showing {startIndex + 1}–
                {Math.min(startIndex + pageItems.length, filteredExtensions.length)} of{' '}
                {filteredExtensions.length}
              </span>

              {totalPages > 1 ? (
                <div className="flex items-center gap-2">
                  <button
                    type="button"
                    disabled={currentPage <= 1}
                    onClick={() => setPage((current) => Math.max(1, current - 1))}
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
                    onClick={() => setPage((current) => Math.min(totalPages, current + 1))}
                    className="inline-flex items-center gap-1 rounded-lg border border-[#263049] bg-[#141926] px-2.5 py-1 font-medium text-slate-200 transition hover:bg-[#1C2336] disabled:opacity-40"
                  >
                    Next
                    <ChevronRight className="h-3.5 w-3.5" />
                  </button>
                </div>
              ) : null}
            </div>
          </>
        )}
      </section>

      {reviewBundle ? (
        <ExtensionTrustModal
          bundle={reviewBundle}
          trustGateName={trustGateName}
          statusLabel={trustBadge(reviewBundle).label}
          hasEcosystems={hasEcosystems}
          busy={isBusy(reviewBundle.id)}
          error={trustError}
          onApprove={(target) => void handleApprove(target)}
          onDisable={(target) => void handleDisable(target)}
          onClose={() => {
            reviewBundleRef.current = null;
            setTrustError(null);
            setReviewBundle(null);
          }}
        />
      ) : null}

      {settingsBundle ? (
        <ExtensionSettingsModal
          key={settingsBundle.id}
          extensionName={settingsBundle.name}
          settings={settingsBundle.settings ?? EMPTY_EXTENSION_SETTINGS}
          saving={savingSettings}
          onSave={(updates) => handleSaveSettings(settingsBundle, updates)}
          onClose={() => {
            settingsBundleRef.current = null;
            setSettingsBundle(null);
          }}
        />
      ) : null}
    </div>
  );
}
