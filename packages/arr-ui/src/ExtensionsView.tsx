import { useCallback, useEffect, useRef, useState, type FormEvent, type ReactNode } from 'react';
import {
  AlertTriangle,
  Globe,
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
import { isAbortError, useBusyIds, useLatestRequest } from './async';
import { ExtensionReposSection } from './ExtensionReposSection';
import { ExtensionSettingsModal } from './ExtensionSettingsModal';
import { ExtensionTrustModal } from './ExtensionTrustModal';
import { ApiError, formatShortSha, normalizeVersion } from './http';
import { Badge, ErrorBanner, NoticeBanner, type BadgeTone } from './ui';

export type {
  ArrExtensionBundle,
  ArrExtensionRepo,
  ArrExtensionTrustStatus,
  ArrExtensionsApi,
};

const EMPTY_EXTENSION_SETTINGS: Record<string, unknown> = {};

function trustBadge(bundle: Pick<ArrExtensionBundle, 'trustStatus' | 'installed'>): {
  label: string;
  tone: BadgeTone;
} {
  if (!bundle.installed && bundle.trustStatus === 'pending_approval') {
    return { label: 'Available', tone: 'neutral' };
  }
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

function formatLanguageSummary(languages: readonly string[]): string {
  if (languages.length <= 4) {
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

type BundleFilter = 'all' | 'installed' | 'needs_review';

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
  subtitle,
  repoUrlPlaceholder = 'https://example.org/extensions/index.json',
  emptyBundlesMessage = 'No extension bundles found. Add a repository above to browse available bundles.',
  awaitingReviewHint,
  ecosystems,
  defaultEcosystem,
}: ArrExtensionsViewProps) {
  const hasEcosystems = Boolean(ecosystems && ecosystems.length > 0);
  const initialEcosystem = defaultEcosystem ?? ecosystems?.[0] ?? '';

  const [repos, setRepos] = useState<ArrExtensionRepo[]>([]);
  const [extensions, setExtensions] = useState<ArrExtensionBundle[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(null);

  const [repoName, setRepoName] = useState('');
  const [repoUrl, setRepoUrl] = useState('');
  const [repoEcosystem, setRepoEcosystem] = useState(initialEcosystem);
  const [addingRepo, setAddingRepo] = useState(false);
  const [bundleQuery, setBundleQuery] = useState('');
  const [bundleFilter, setBundleFilter] = useState<BundleFilter>('all');

  const [reviewBundle, setReviewBundle] = useState<ArrExtensionBundle | null>(null);
  const [trustError, setTrustError] = useState<string | null>(null);
  const [settingsBundle, setSettingsBundle] = useState<ArrExtensionBundle | null>(null);
  const [savingSettings, setSavingSettings] = useState(false);
  const { addBusyId, removeBusyId, isBusy } = useBusyIds();
  const loadRequest = useLatestRequest();
  const extensionsRef = useRef<ArrExtensionBundle[]>([]);
  const reviewBundleRef = useRef<ArrExtensionBundle | null>(null);
  const settingsBundleRef = useRef<ArrExtensionBundle | null>(null);

  useEffect(() => {
    extensionsRef.current = extensions;
  }, [extensions]);

  useEffect(() => {
    reviewBundleRef.current = reviewBundle;
    setTrustError(null);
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
      extensionsRef.current = bundleItems;
      setRepos(repoItems);
      setExtensions(bundleItems);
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

  async function handleAddRepo(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (addingRepo) return;
    if (!repoName.trim() || !repoUrl.trim()) return;
    setAddingRepo(true);
    setError(null);
    setNotice(null);
    try {
      const input: { name: string; indexUrl: string; ecosystem?: string } = {
        name: repoName.trim(),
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
      setNotice(
        created.ecosystem
          ? `Added ${created.ecosystem} repository "${created.name}".`
          : `Added extension repository "${created.name}".`,
      );
    } catch (caught) {
      setError(caught instanceof ApiError ? caught.message : 'Failed to add repository.');
    } finally {
      setAddingRepo(false);
    }
  }

  async function handleSyncRepo(repo: ArrExtensionRepo) {
    addBusyId(repo.id);
    setError(null);
    setNotice(null);
    try {
      const synced = await api.syncExtensionRepo(repo.id);
      const syncedById = new Map(synced.map((item) => [item.id, item]));
      setExtensions((current) => {
        const byId = new Map(current.map((item) => [item.id, item]));
        for (const item of synced) {
          byId.set(item.id, item);
        }
        return Array.from(byId.values());
      });
      setReviewBundle((current) => (current ? (syncedById.get(current.id) ?? current) : null));
      setSettingsBundle((current) => (current ? (syncedById.get(current.id) ?? current) : null));
      setNotice(
        `Synced repository "${repo.name}" (${synced.length} bundle${synced.length === 1 ? '' : 's'}).`,
      );
    } catch (caught) {
      setError(caught instanceof ApiError ? caught.message : 'Failed to sync repository.');
    } finally {
      removeBusyId(repo.id);
    }
  }

  async function handleDeleteRepo(repo: ArrExtensionRepo) {
    addBusyId(repo.id);
    setError(null);
    setNotice(null);
    try {
      await api.deleteExtensionRepo(repo.id);
      extensionsRef.current = extensionsRef.current.filter((item) => item.repoId !== repo.id);
      setRepos((current) => current.filter((item) => item.id !== repo.id));
      setExtensions((current) => current.filter((item) => item.repoId !== repo.id));
      if (reviewBundleRef.current?.repoId === repo.id) {
        reviewBundleRef.current = null;
        setTrustError(null);
      }
      if (settingsBundleRef.current?.repoId === repo.id) {
        settingsBundleRef.current = null;
      }
      setReviewBundle((current) => (current?.repoId === repo.id ? null : current));
      setSettingsBundle((current) => (current?.repoId === repo.id ? null : current));
      setNotice(`Removed repository "${repo.name}".`);
    } catch (caught) {
      setError(caught instanceof ApiError ? caught.message : 'Failed to remove repository.');
    } finally {
      removeBusyId(repo.id);
    }
  }

  async function handleInstall(bundle: ArrExtensionBundle) {
    addBusyId(bundle.id);
    setError(null);
    setNotice(null);
    try {
      const installed = await api.installExtension(bundle.id);
      const stillExists = extensionsRef.current.some((item) => item.id === bundle.id);
      setExtensions((current) =>
        current.map((item) => (item.id === bundle.id ? installed : item)),
      );
      if (
        stillExists &&
        (installed.trustStatus === 'pending_approval' ||
          installed.trustStatus === 'digest_changed')
      ) {
        if (settingsBundleRef.current !== null) {
          setNotice(
            `Installed "${installed.name}". Close Settings and select Review Trust Gate to approve it.`,
          );
        } else {
          setReviewBundle((current) =>
            current === null || current.id === bundle.id ? installed : current,
          );
        }
      } else if (stillExists) {
        setNotice(`Installed "${installed.name}".`);
      }
    } catch (caught) {
      setError(caught instanceof ApiError ? caught.message : 'Failed to install extension bundle.');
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
    setNotice(null);
    try {
      const updated = await api.approveExtension(bundle.id, bundle.sha256);
      setExtensions((current) =>
        current.map((item) => (item.id === bundle.id ? updated : item)),
      );
      if (reviewBundleRef.current?.id === bundle.id) {
        reviewBundleRef.current = null;
        setTrustError(null);
      }
      setReviewBundle((current) => (current?.id === bundle.id ? null : current));
      setNotice(`Approved "${bundle.name}" (${formatShortSha(bundle.sha256)}).`);
    } catch (caught) {
      const message = caught instanceof ApiError ? caught.message : 'Failed to approve extension.';
      if (reviewBundleRef.current?.id === bundle.id) {
        setTrustError(message);
      } else {
        setError(message);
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
    setNotice(null);
    try {
      const updated = await api.disableExtension(bundle.id);
      setExtensions((current) =>
        current.map((item) => (item.id === bundle.id ? updated : item)),
      );
      if (reviewBundleRef.current?.id === bundle.id) {
        reviewBundleRef.current = null;
        setTrustError(null);
      }
      setReviewBundle((current) => (current?.id === bundle.id ? null : current));
      setNotice(`Disabled "${bundle.name}".`);
    } catch (caught) {
      const message = caught instanceof ApiError ? caught.message : 'Failed to disable extension.';
      if (reviewBundleRef.current?.id === bundle.id) {
        setTrustError(message);
      } else {
        setError(message);
      }
    } finally {
      removeBusyId(bundle.id);
    }
  }

  async function handleSaveSettings(bundle: ArrExtensionBundle, updates: Record<string, unknown>) {
    setSavingSettings(true);
    setNotice(null);
    try {
      const updated = await api.updateExtensionSettings(bundle.id, updates);
      setExtensions((current) =>
        current.map((item) => (item.id === bundle.id ? updated : item)),
      );
      setError(null);
      if (settingsBundleRef.current?.id === bundle.id) {
        settingsBundleRef.current = null;
      }
      setSettingsBundle((current) => (current?.id === bundle.id ? null : current));
      setNotice(`Saved settings for "${bundle.name}".`);
    } catch (caught) {
      const message =
        caught instanceof ApiError ? caught.message : 'Failed to save extension settings.';
      throw new Error(message);
    } finally {
      setSavingSettings(false);
    }
  }

  const awaitingReview = extensions.filter(bundleNeedsActionableReview);
  const normalizedBundleQuery = bundleQuery.trim().toLowerCase();
  const effectiveFilter: BundleFilter =
    bundleFilter === 'needs_review' && awaitingReview.length === 0 ? 'all' : bundleFilter;
  const visibleExtensions = [...extensions]
    .filter((bundle) => {
      if (effectiveFilter === 'installed' && !bundle.installed) {
        return false;
      }
      if (effectiveFilter === 'needs_review' && !bundleNeedsActionableReview(bundle)) {
        return false;
      }
      if (!normalizedBundleQuery) {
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
      return haystack.includes(normalizedBundleQuery);
    })
    .sort((left, right) => {
      const tierDiff = bundleSortTier(left) - bundleSortTier(right);
      if (tierDiff !== 0) return tierDiff;
      return left.name.localeCompare(right.name);
    });

  return (
    <div className="space-y-6">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-end sm:justify-between">
        <div>
          <h1 className="text-2xl font-semibold tracking-tight text-white">Extensions</h1>
          <p className="mt-1 text-sm text-slate-400">
            {subtitle ?? (
              <>
                Manage extension repositories gated by{' '}
                <span className="font-medium text-slate-200">{trustGateName}</span> SHA-256
                verification.
              </>
            )}
          </p>
        </div>
        <button
          type="button"
          onClick={() => void loadExtensions()}
          disabled={loading}
          className="inline-flex items-center gap-2 rounded-lg border border-[#232B40] bg-[#111520] px-3 py-2 text-sm font-medium text-slate-200 transition hover:bg-[#192033] disabled:opacity-50"
        >
          <RefreshCw className={`h-4 w-4 ${loading ? 'animate-spin' : ''}`} />
          Refresh
        </button>
      </div>

      {error ? <ErrorBanner message={error} /> : null}
      {notice ? <NoticeBanner message={notice} /> : null}

      {awaitingReview.length > 0 ? (
        <div className="flex items-start gap-3 rounded-xl border border-amber-500/40 bg-amber-500/10 p-4 text-sm text-amber-200">
          <AlertTriangle className="mt-0.5 h-5 w-5 shrink-0" />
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

      <section className="rounded-xl border border-[#1F2638] bg-[#111520] p-5">
        <div className="mb-4 flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <h2 className="text-base font-semibold text-white">Installed & Available Bundles</h2>
          {extensions.length > 0 ? (
            <div className="flex flex-wrap items-center gap-2">
              <div className="relative">
                <Search className="pointer-events-none absolute top-1/2 left-2.5 h-3.5 w-3.5 -translate-y-1/2 text-slate-500" />
                <input
                  type="search"
                  aria-label="Filter extensions"
                  value={bundleQuery}
                  onChange={(event) => setBundleQuery(event.target.value)}
                  placeholder="Filter extensions…"
                  className="w-48 rounded-lg border border-[#232B40] bg-[#0B0D14] py-1.5 pr-3 pl-8 text-xs text-white placeholder-slate-500 focus:border-indigo-500 focus:outline-none"
                />
              </div>
              <div className="flex items-center gap-1 rounded-lg border border-[#1F2638] bg-[#0B0D14] p-0.5 text-xs">
                {(
                  [
                    { id: 'all', label: 'All' },
                    { id: 'installed', label: 'Installed' },
                    ...(awaitingReview.length > 0
                      ? [{ id: 'needs_review' as const, label: 'Needs Review' }]
                      : []),
                  ] as const
                ).map((option) => (
                  <button
                    key={option.id}
                    type="button"
                    aria-pressed={effectiveFilter === option.id}
                    onClick={() => setBundleFilter(option.id)}
                    className={`rounded-md px-2.5 py-1 font-medium transition ${
                      effectiveFilter === option.id
                        ? 'bg-indigo-600 text-white'
                        : 'text-slate-400 hover:text-slate-200'
                    }`}
                  >
                    {option.label}
                  </button>
                ))}
              </div>
            </div>
          ) : null}
        </div>
        {extensions.length === 0 ? (
          <p className="py-6 text-center text-xs text-slate-500">{emptyBundlesMessage}</p>
        ) : visibleExtensions.length === 0 ? (
          <p className="py-6 text-center text-xs text-slate-500">
            No extension bundles match your current filter.
          </p>
        ) : (
          <div className="space-y-3">
            {visibleExtensions.map((bundle) => {
              const badge = trustBadge(bundle);
              const needsReview =
                bundle.trustStatus === 'pending_approval' ||
                bundle.trustStatus === 'digest_changed';
              const trimmedSha = bundle.sha256.trim();
              const showReviewButton = needsReview && (bundle.installed || trimmedSha.length > 0);
              const showSettingsButton =
                bundle.installed || Object.keys(bundle.settings ?? {}).length > 0;
              const busy = isBusy(bundle.id);

              return (
                <div
                  key={bundle.id}
                  className="flex flex-col justify-between gap-4 rounded-lg border border-[#1F2638] bg-[#0B0D14] p-4 sm:flex-row sm:items-center"
                >
                  <div className="min-w-0 space-y-1.5">
                    <div className="flex flex-wrap items-center gap-2">
                      <span className="text-sm font-semibold text-white">{bundle.name}</span>
                      <Badge>v{normalizeVersion(bundle.version)}</Badge>
                      {hasEcosystems && bundle.ecosystem ? (
                        <Badge tone="indigo">{bundle.ecosystem}</Badge>
                      ) : null}
                      {bundle.apiFamily ? <Badge tone="neutral">{bundle.apiFamily}</Badge> : null}
                      {bundle.languages && bundle.languages.length > 0 ? (
                        <Badge tone="neutral" title={bundle.languages.join(', ')}>
                          {formatLanguageSummary(bundle.languages)}
                        </Badge>
                      ) : null}
                      {bundle.contentRating ? (
                        <Badge tone={contentRatingTone(bundle.contentRating)}>
                          {bundle.contentRating}
                        </Badge>
                      ) : null}
                      <Badge tone={badge.tone}>
                        {bundleNeedsActionableReview(bundle) ? (
                          <ShieldAlert className="h-3 w-3" />
                        ) : bundle.trustStatus === 'approved' ? (
                          <ShieldCheck className="h-3 w-3" />
                        ) : null}
                        {badge.label}
                      </Badge>
                    </div>
                    {bundle.description ? (
                      <p className="text-xs text-slate-400">{bundle.description}</p>
                    ) : null}
                    <div className="flex flex-wrap items-center gap-3 text-[11px] text-slate-400">
                      {trimmedSha ? (
                        <span className="font-mono">SHA-256: {formatShortSha(trimmedSha)}</span>
                      ) : (
                        <span className="text-slate-500">SHA-256 verified on install</span>
                      )}
                      {bundle.allowedHosts !== undefined && bundle.allowedHosts.length > 0 ? (
                        <span className="inline-flex items-center gap-1">
                          <Globe className="h-3 w-3" />
                          {bundle.allowedHosts.length} allowed host
                          {bundle.allowedHosts.length === 1 ? '' : 's'}
                        </span>
                      ) : null}
                      {bundle.jpProxyPolicy !== undefined ? (
                        <span>JP Proxy: {bundle.jpProxyPolicy}</span>
                      ) : null}
                    </div>
                  </div>

                  <div className="flex shrink-0 flex-wrap gap-2">
                    {!bundle.installed ? (
                      <button
                        type="button"
                        disabled={busy}
                        onClick={() => void handleInstall(bundle)}
                        className="rounded-lg bg-indigo-600 px-3 py-1.5 text-xs font-semibold text-white transition hover:bg-indigo-500 disabled:opacity-50"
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
                        className="rounded-lg bg-amber-500 px-3 py-1.5 text-xs font-semibold text-slate-950 transition hover:bg-amber-400"
                      >
                        Review Trust Gate
                      </button>
                    ) : null}

                    {bundle.trustStatus === 'approved' || bundle.trustStatus === 'disabled' ? (
                      <button
                        type="button"
                        onClick={() => {
                          reviewBundleRef.current = bundle;
                          setTrustError(null);
                          setReviewBundle(bundle);
                        }}
                        className="rounded-lg border border-[#263049] bg-[#141926] px-3 py-1.5 text-xs font-medium text-slate-200 transition hover:bg-[#1C2336]"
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
                        className="inline-flex items-center gap-1 rounded-lg border border-[#263049] bg-[#141926] px-3 py-1.5 text-xs font-medium text-slate-200 transition hover:bg-[#1C2336]"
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
                        className="rounded-lg border border-rose-500/35 bg-rose-500/10 px-3 py-1.5 text-xs font-medium text-rose-200 transition hover:bg-rose-500/20 disabled:opacity-50"
                      >
                        Disable
                      </button>
                    ) : null}
                  </div>
                </div>
              );
            })}
          </div>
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
