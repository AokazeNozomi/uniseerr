import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import {
  AlertTriangle,
  Eye,
  Loader2,
  Pencil,
  Play,
  Plus,
  Search,
  Trash2,
  X,
} from 'lucide-react';
import { useEffect, useMemo, useState } from 'react';
import { useSearchParams } from 'react-router-dom';
import { useAuth } from '../../app/AuthGate';
import { apiFetch, ApiError } from '../../core/api/client';
import { getDiscoverProviders } from '../../core/api/extensions';
import {
  MEDIA_DOMAINS,
  mediaDomainLabel,
  type MediaDomain,
  type WatchRule,
} from '../../core/api/types';
import { useDebouncedValue } from '../../core/hooks/useDebouncedValue';
import { Badge } from '../../core/ui/Badge';
import { ConfirmDialog } from '../../core/ui/ConfirmDialog';
import { EmptyState } from '../../core/ui/EmptyState';
import { LoadingState } from '../../core/ui/LoadingState';
import { ModalDialog } from '../../core/ui/ModalDialog';
import { QueryErrorBanner } from '../../core/ui/QueryErrorBanner';
import { SearchableSelect, type SearchableSelectOption } from '../../core/ui/SearchableSelect';
import { ToggleSwitch } from '../../core/ui/ToggleSwitch';
import { useToast } from '../../core/ui/ToastProvider';

interface WatchRuleRunResponse {
  ruleId: string;
  pagesScanned: number;
  matches?: unknown[];
}

interface WatchRuleDraft {
  name: string;
  mediaType: MediaDomain;
  providerId: string;
  query: string;
  maxPagesInput: string;
  isAdult: boolean;
  autoRequest: boolean;
}

const EMPTY_DRAFT: WatchRuleDraft = {
  name: '',
  mediaType: 'manga',
  providerId: '',
  query: '',
  maxPagesInput: '3',
  isAdult: false,
  autoRequest: false,
};

function parseMediaDomain(raw: string | null): MediaDomain {
  const normalized = (raw ?? '').trim().toLowerCase();
  const match = MEDIA_DOMAINS.find((entry) => entry.value === normalized);
  return match ? match.value : 'manga';
}

function formatTimestamp(raw?: string): string | null {
  if (!raw) {
    return null;
  }
  const date = new Date(raw);
  if (Number.isNaN(date.getTime())) {
    return null;
  }
  return date.toLocaleString(undefined, {
    dateStyle: 'medium',
    timeStyle: 'short',
  });
}

export function WatchRulesPage() {
  const auth = useAuth();
  const queryClient = useQueryClient();
  const { pushToast } = useToast();
  const [searchParams, setSearchParams] = useSearchParams();

  const [searchInput, setSearchInput] = useState('');
  const debouncedSearch = useDebouncedValue(searchInput, 150);

  const [modalOpen, setModalOpen] = useState(false);
  const [editingRule, setEditingRule] = useState<WatchRule | null>(null);
  const [draft, setDraft] = useState<WatchRuleDraft>(EMPTY_DRAFT);
  const [maxPagesError, setMaxPagesError] = useState<string | null>(null);
  const [providerError, setProviderError] = useState<string | null>(null);
  const [deleteTarget, setDeleteTarget] = useState<WatchRule | null>(null);
  const [runningRuleId, setRunningRuleId] = useState<string | null>(null);

  const rulesQuery = useQuery({
    queryKey: ['watch-rules'],
    queryFn: () => apiFetch<{ items: WatchRule[] }>('/api/v1/watch-rules'),
  });

  const providersQuery = useQuery({
    queryKey: ['discover-providers'],
    retry: false,
    queryFn: ({ signal }) => getDiscoverProviders(signal),
  });

  const providerNameMap = useMemo(() => {
    const map = new Map<string, string>();
    const items = providersQuery.data?.items;
    if (Array.isArray(items)) {
      for (const provider of items) {
        map.set(provider.id.toLowerCase(), provider.name);
      }
    }
    return map;
  }, [providersQuery.data]);

  const providerOptions = useMemo<SearchableSelectOption[]>(() => {
    const items = providersQuery.data?.items;
    const options: SearchableSelectOption[] = Array.isArray(items)
      ? items.map((provider) => ({
          value: provider.id,
          label: provider.name,
          description: provider.media.length > 0 ? provider.media.join(', ') : undefined,
          group: provider.isBuiltin ? 'Built-in' : 'Extensions',
        }))
      : [];
    if (
      draft.providerId &&
      !options.some((option) => option.value.toLowerCase() === draft.providerId.toLowerCase())
    ) {
      options.unshift({
        value: draft.providerId,
        label: draft.providerId.toUpperCase(),
        group: 'Current',
      });
    }
    return options;
  }, [providersQuery.data, draft.providerId]);

  // Support Discover's "Watch this search" shortcut: /watch-rules?query=...&providerId=...&mediaType=...
  useEffect(() => {
    const queryParam = searchParams.get('query')?.trim() ?? '';
    const providerParam = searchParams.get('providerId')?.trim() ?? '';
    const mediaTypeParam = searchParams.get('mediaType');
    if (!queryParam && !providerParam && !mediaTypeParam) {
      return;
    }
    setEditingRule(null);
    setDraft({
      name: queryParam,
      mediaType: parseMediaDomain(mediaTypeParam),
      providerId: providerParam,
      query: queryParam,
      maxPagesInput: '3',
      isAdult: false,
      autoRequest: false,
    });
    setMaxPagesError(null);
    setProviderError(null);
    setModalOpen(true);
    setSearchParams(
      (previous) => {
        const next = new URLSearchParams(previous);
        next.delete('query');
        next.delete('providerId');
        next.delete('mediaType');
        return next;
      },
      { replace: true },
    );
  }, [searchParams, setSearchParams]);

  const saveMutation = useMutation({
    mutationFn: ({ target, maxPages }: { target: WatchRule | null; maxPages: number }) => {
      if (target) {
        return apiFetch<WatchRule>(`/api/v1/watch-rules/${encodeURIComponent(target.id)}`, {
          method: 'PATCH',
          body: JSON.stringify({
            name: draft.name.trim(),
            query: draft.query.trim(),
            maxPages,
            isAdult: auth.effectiveAllowAdult ? draft.isAdult : false,
            autoRequest: draft.autoRequest,
          }),
        });
      }
      return apiFetch<WatchRule>('/api/v1/watch-rules', {
        method: 'POST',
        body: JSON.stringify({
          name: draft.name.trim(),
          mediaType: draft.mediaType,
          providerId: draft.providerId.trim(),
          query: draft.query.trim(),
          maxPages,
          isAdult: auth.effectiveAllowAdult ? draft.isAdult : false,
          autoRequest: draft.autoRequest,
        }),
      });
    },
    onSuccess: async (_data, variables) => {
      pushToast(variables.target ? 'Watch rule updated' : 'Watch rule created', 'success');
      closeModal();
      await queryClient.invalidateQueries({ queryKey: ['watch-rules'] });
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Unable to save rule', 'error');
    },
  });

  const updateMutation = useMutation({
    mutationFn: ({ id, patch }: { id: string; patch: Partial<WatchRule> }) =>
      apiFetch<WatchRule>(`/api/v1/watch-rules/${encodeURIComponent(id)}`, {
        method: 'PATCH',
        body: JSON.stringify(patch),
      }),
    onSuccess: async () => {
      await queryClient.invalidateQueries({ queryKey: ['watch-rules'] });
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Unable to update rule', 'error');
    },
  });

  const runMutation = useMutation({
    mutationFn: (rule: WatchRule) => {
      setRunningRuleId(rule.id);
      return apiFetch<WatchRuleRunResponse>(
        `/api/v1/watch-rules/${encodeURIComponent(rule.id)}/run`,
        { method: 'POST' },
      );
    },
    onSuccess: async (result) => {
      const matchCount = Array.isArray(result?.matches) ? result.matches.length : 0;
      const pages = typeof result?.pagesScanned === 'number' ? result.pagesScanned : 0;
      pushToast(
        `Checked ${pages} ${pages === 1 ? 'page' : 'pages'} — ${matchCount} ${matchCount === 1 ? 'match' : 'matches'} found`,
        'success',
      );
      await queryClient.invalidateQueries({ queryKey: ['watch-rules'] });
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Unable to run rule', 'error');
    },
    onSettled: () => {
      setRunningRuleId(null);
    },
  });

  const deleteMutation = useMutation({
    mutationFn: (id: string) =>
      apiFetch(`/api/v1/watch-rules/${encodeURIComponent(id)}`, { method: 'DELETE' }),
    onSuccess: async () => {
      setDeleteTarget(null);
      pushToast('Watch rule deleted', 'success');
      await queryClient.invalidateQueries({ queryKey: ['watch-rules'] });
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Unable to delete rule', 'error');
    },
  });

  function openCreateModal() {
    setEditingRule(null);
    setDraft(EMPTY_DRAFT);
    setMaxPagesError(null);
    setProviderError(null);
    setModalOpen(true);
  }

  function openEditModal(rule: WatchRule) {
    setEditingRule(rule);
    setDraft({
      name: rule.name,
      mediaType: rule.mediaType,
      providerId: rule.providerId,
      query: rule.query,
      maxPagesInput: String(rule.maxPages),
      isAdult: rule.isAdult,
      autoRequest: rule.autoRequest,
    });
    setMaxPagesError(null);
    setProviderError(null);
    setModalOpen(true);
  }

  function closeModal() {
    setModalOpen(false);
    setEditingRule(null);
    setDraft(EMPTY_DRAFT);
    setMaxPagesError(null);
    setProviderError(null);
  }

  function handleSave(event: React.FormEvent) {
    event.preventDefault();
    let valid = true;
    if (!editingRule && !draft.providerId.trim()) {
      setProviderError('Select an extension.');
      valid = false;
    } else {
      setProviderError(null);
    }
    const rawPages = draft.maxPagesInput.trim();
    const parsedPages = /^\d+$/.test(rawPages) ? Number(rawPages) : Number.NaN;
    if (!Number.isInteger(parsedPages) || parsedPages < 1 || parsedPages > 20) {
      setMaxPagesError('Max pages must be an integer between 1 and 20.');
      valid = false;
    } else {
      setMaxPagesError(null);
    }
    if (!valid) {
      return;
    }
    saveMutation.mutate({ target: editingRule, maxPages: parsedPages });
  }

  const rules = useMemo(
    () => (Array.isArray(rulesQuery.data?.items) ? rulesQuery.data.items : []),
    [rulesQuery.data],
  );

  const filteredRules = useMemo(() => {
    const normalized = debouncedSearch.trim().toLowerCase();
    if (!normalized) {
      return rules;
    }
    return rules.filter((rule) => {
      const providerLabel = providerNameMap.get(rule.providerId.toLowerCase()) ?? '';
      return [rule.name, rule.query, rule.providerId, providerLabel, rule.mediaType]
        .join(' ')
        .toLowerCase()
        .includes(normalized);
    });
  }, [rules, debouncedSearch, providerNameMap]);

  return (
    <div className="space-y-6">
      <div className="flex flex-wrap items-center justify-between gap-4">
        <h1 className="text-2xl font-bold tracking-tight text-white">Watch Rules</h1>

        <button
          type="button"
          onClick={openCreateModal}
          className="inline-flex items-center gap-1.5 rounded-xl bg-sky-600 px-4 py-2 text-sm font-semibold text-white transition hover:bg-sky-500"
        >
          <Plus className="h-4 w-4" aria-hidden="true" />
          New Rule
        </button>
      </div>

      {rules.length > 0 ? (
        <div className="relative max-w-md">
          <Search
            className="pointer-events-none absolute top-1/2 left-3 h-4 w-4 -translate-y-1/2 text-slate-500"
            aria-hidden="true"
          />
          <input
            type="search"
            value={searchInput}
            onChange={(event) => setSearchInput(event.target.value)}
            placeholder="Search watch rules…"
            aria-label="Search watch rules"
            className="w-full rounded-xl border border-slate-700 bg-[#141c2f] py-2 pr-8 pl-9 text-sm text-white placeholder-slate-400 transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
          />
          {searchInput ? (
            <button
              type="button"
              onClick={() => setSearchInput('')}
              aria-label="Clear rule search"
              className="absolute top-1/2 right-2 -translate-y-1/2 rounded p-1 text-slate-400 hover:text-white"
            >
              <X className="h-3.5 w-3.5" aria-hidden="true" />
            </button>
          ) : null}
        </div>
      ) : null}

      {rulesQuery.isLoading ? (
        <LoadingState label="Loading watch rules…" />
      ) : rulesQuery.isError ? (
        <QueryErrorBanner
          error={rulesQuery.error}
          fallbackMessage="Unable to load watch rules."
          onRetry={() => void rulesQuery.refetch()}
        />
      ) : rules.length === 0 ? (
        <EmptyState
          icon={Eye}
          title="No watch rules configured"
          description="Create a watch rule to automatically monitor new releases."
          action={
            <button
              type="button"
              onClick={openCreateModal}
              className="inline-flex items-center gap-1.5 rounded-xl bg-sky-600 px-4 py-2 text-sm font-semibold text-white transition hover:bg-sky-500"
            >
              <Plus className="h-4 w-4" aria-hidden="true" />
              New Rule
            </button>
          }
        />
      ) : filteredRules.length === 0 ? (
        <EmptyState
          icon={Eye}
          title="No matching watch rules"
          description="Try another search query."
          action={
            <button
              type="button"
              onClick={() => setSearchInput('')}
              className="rounded-xl border border-slate-700 bg-slate-900/70 px-4 py-2 text-xs font-semibold text-slate-200 hover:bg-slate-800"
            >
              Clear search
            </button>
          }
        />
      ) : (
        <div className="space-y-3">
          {filteredRules.map((rule) => {
            const lastRunLabel = formatTimestamp(rule.lastRunAt);
            const providerDisplay =
              providerNameMap.get(rule.providerId.toLowerCase()) ?? rule.providerId.toUpperCase();
            const isRunning = runningRuleId === rule.id;

            return (
              <div
                key={rule.id}
                className="flex flex-col gap-4 rounded-2xl border border-slate-800/90 bg-[#141c2f] p-4 transition hover:border-slate-700/80 lg:flex-row lg:items-center lg:justify-between"
              >
                <div className="min-w-0 space-y-1.5">
                  <div className="flex flex-wrap items-center gap-2">
                    <h2 className="font-semibold text-white">{rule.name}</h2>
                    <Badge tone="neutral">{mediaDomainLabel(rule.mediaType)}</Badge>
                    <Badge tone="sky">{providerDisplay}</Badge>
                    <Badge tone="neutral">max {rule.maxPages}p</Badge>
                    {rule.autoRequest ? <Badge tone="sky">Auto-Request</Badge> : null}
                    {auth.effectiveAllowAdult && rule.isAdult ? <Badge tone="rose">18+</Badge> : null}
                    {rule.autoPaused ? (
                      <Badge tone="amber">
                        <AlertTriangle className="h-3 w-3" aria-hidden="true" />
                        Auto-Paused
                      </Badge>
                    ) : null}
                  </div>
                  <div className="flex flex-wrap items-center gap-x-4 gap-y-1 text-xs text-slate-400">
                    <span className="truncate">Query: {rule.query}</span>
                    {lastRunLabel ? <span>Last run: {lastRunLabel}</span> : null}
                  </div>
                  {rule.autoPaused && rule.autoPauseReason ? (
                    <p className="text-xs text-amber-200/90">{rule.autoPauseReason}</p>
                  ) : null}
                </div>

                <div className="flex flex-wrap items-center gap-2.5 lg:shrink-0">
                  <button
                    type="button"
                    disabled={!rule.enabled || rule.autoPaused || isRunning}
                    onClick={() => runMutation.mutate(rule)}
                    className="inline-flex items-center gap-1.5 rounded-xl border border-sky-500/40 bg-sky-500/15 px-3 py-1.5 text-xs font-semibold text-sky-200 transition hover:bg-sky-500/25 disabled:cursor-not-allowed disabled:opacity-45"
                  >
                    {isRunning ? (
                      <Loader2 className="h-3.5 w-3.5 animate-spin" aria-hidden="true" />
                    ) : (
                      <Play className="h-3.5 w-3.5" aria-hidden="true" />
                    )}
                    Run Now
                  </button>

                  <label className="inline-flex items-center gap-2 rounded-xl border border-slate-700/80 bg-[#0b0f19] px-2.5 py-1 text-xs text-slate-300">
                    <span>Auto-Request</span>
                    <ToggleSwitch
                      size="sm"
                      checked={rule.autoRequest}
                      disabled={updateMutation.isPending || deleteMutation.isPending}
                      label={`Auto-request for ${rule.name}`}
                      onChange={(nextValue) =>
                        updateMutation.mutate({
                          id: rule.id,
                          patch: { autoRequest: nextValue },
                        })
                      }
                    />
                  </label>

                  {rule.autoPaused ? (
                    <button
                      type="button"
                      disabled={updateMutation.isPending || deleteMutation.isPending}
                      onClick={() =>
                        updateMutation.mutate({
                          id: rule.id,
                          patch: { enabled: true, autoPaused: false },
                        })
                      }
                      className="rounded-xl bg-amber-500/20 px-3 py-1.5 text-xs font-semibold text-amber-200 transition hover:bg-amber-500/30 disabled:opacity-50"
                    >
                      Resume
                    </button>
                  ) : (
                    <label className="inline-flex items-center gap-2 rounded-xl border border-slate-700/80 bg-[#0b0f19] px-2.5 py-1 text-xs text-slate-300">
                      <span>{rule.enabled ? 'Enabled' : 'Paused'}</span>
                      <ToggleSwitch
                        size="sm"
                        checked={rule.enabled}
                        disabled={updateMutation.isPending || deleteMutation.isPending}
                        label={`Enable ${rule.name}`}
                        onChange={(nextValue) =>
                          updateMutation.mutate({
                            id: rule.id,
                            patch: { enabled: nextValue, autoPaused: false },
                          })
                        }
                      />
                    </label>
                  )}

                  <button
                    type="button"
                    disabled={updateMutation.isPending || deleteMutation.isPending}
                    onClick={() => openEditModal(rule)}
                    aria-label={`Edit ${rule.name}`}
                    className="rounded-xl border border-slate-700 p-2 text-slate-300 transition hover:bg-slate-800 hover:text-white disabled:opacity-50"
                  >
                    <Pencil className="h-4 w-4" aria-hidden="true" />
                  </button>

                  <button
                    type="button"
                    disabled={updateMutation.isPending || deleteMutation.isPending}
                    onClick={() => setDeleteTarget(rule)}
                    aria-label={`Delete ${rule.name}`}
                    className="rounded-xl border border-slate-700 p-2 text-slate-400 transition hover:border-rose-500/50 hover:text-rose-300 disabled:opacity-50"
                  >
                    <Trash2 className="h-4 w-4" aria-hidden="true" />
                  </button>
                </div>
              </div>
            );
          })}
        </div>
      )}

      <ModalDialog
        open={modalOpen}
        title={editingRule ? `Edit ${editingRule.name}` : 'New Watch Rule'}
        onClose={closeModal}
        dismissible={!saveMutation.isPending}
        maxWidthClass="max-w-xl"
      >
        <form onSubmit={handleSave} className="space-y-4">
          <div>
            <label htmlFor="rule-name" className="mb-1 block text-xs font-medium text-slate-300">
              Rule Name
            </label>
            <input
              id="rule-name"
              required
              value={draft.name}
              onChange={(event) => setDraft((prev) => ({ ...prev, name: event.target.value }))}
              placeholder="Favorite series releases"
              className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
            />
          </div>

          <div className="grid gap-4 sm:grid-cols-2">
            <div>
              <label htmlFor="rule-domain" className="mb-1 block text-xs font-medium text-slate-300">
                Domain
              </label>
              <select
                id="rule-domain"
                disabled={Boolean(editingRule)}
                value={draft.mediaType}
                onChange={(event) =>
                  setDraft((prev) => ({ ...prev, mediaType: event.target.value as MediaDomain }))
                }
                className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30 disabled:opacity-60"
              >
                {MEDIA_DOMAINS.map((domain) => (
                  <option key={domain.value} value={domain.value}>
                    {domain.label}
                  </option>
                ))}
              </select>
            </div>

            <div>
              <label htmlFor="rule-provider" className="mb-1 block text-xs font-medium text-slate-300">
                Extension
              </label>
              <SearchableSelect
                id="rule-provider"
                options={providerOptions}
                value={draft.providerId}
                disabled={Boolean(editingRule)}
                onChange={(nextValue) => {
                  setDraft((prev) => ({ ...prev, providerId: nextValue }));
                  if (providerError) {
                    setProviderError(null);
                  }
                }}
                placeholder="Select extension…"
                searchPlaceholder="Filter extensions…"
                emptyMessage="No extensions available."
                ariaLabel="Extension"
              />
              {providerError ? (
                <p role="alert" className="mt-1 text-xs text-rose-300">
                  {providerError}
                </p>
              ) : null}
            </div>
          </div>

          <div className="grid gap-4 sm:grid-cols-3">
            <div className="sm:col-span-2">
              <label htmlFor="rule-query" className="mb-1 block text-xs font-medium text-slate-300">
                Search Query
              </label>
              <input
                id="rule-query"
                required
                value={draft.query}
                onChange={(event) => setDraft((prev) => ({ ...prev, query: event.target.value }))}
                placeholder="Artist, tag, or keyword…"
                className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
              />
            </div>

            <div>
              <label
                htmlFor="rule-max-pages"
                className="mb-1 block text-xs font-medium text-slate-300"
              >
                Max Pages
              </label>
              <input
                id="rule-max-pages"
                type="number"
                min={1}
                max={20}
                value={draft.maxPagesInput}
                onChange={(event) => {
                  setDraft((prev) => ({ ...prev, maxPagesInput: event.target.value }));
                  if (maxPagesError) {
                    setMaxPagesError(null);
                  }
                }}
                onBlur={() => {
                  const rawPages = draft.maxPagesInput.trim();
                  const parsedPages = /^\d+$/.test(rawPages) ? Number(rawPages) : Number.NaN;
                  if (!Number.isInteger(parsedPages) || parsedPages < 1 || parsedPages > 20) {
                    setMaxPagesError('Max pages must be an integer between 1 and 20.');
                  }
                }}
                className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
              />
            </div>
          </div>

          {maxPagesError ? (
            <p role="alert" className="text-xs text-rose-300">
              {maxPagesError}
            </p>
          ) : null}

          <div className="space-y-3 rounded-xl border border-slate-800 bg-[#0b0f19]/60 p-3.5">
            <div className="flex items-center justify-between gap-3">
              <label htmlFor="rule-auto-request" className="text-sm text-slate-200">
                Auto-request new matches
              </label>
              <ToggleSwitch
                id="rule-auto-request"
                checked={draft.autoRequest}
                onChange={(nextValue) => setDraft((prev) => ({ ...prev, autoRequest: nextValue }))}
                label="Auto-request new matches"
              />
            </div>

            {auth.effectiveAllowAdult ? (
              <div className="flex items-center justify-between gap-3 border-t border-slate-800 pt-3">
                <label htmlFor="rule-is-adult" className="text-sm text-slate-200">
                  Include 18+ results
                </label>
                <ToggleSwitch
                  id="rule-is-adult"
                  checked={draft.isAdult}
                  onChange={(nextValue) => setDraft((prev) => ({ ...prev, isAdult: nextValue }))}
                  label="Include 18+ results"
                />
              </div>
            ) : null}
          </div>

          <div className="flex justify-end gap-2.5 pt-2">
            <button
              type="button"
              disabled={saveMutation.isPending}
              onClick={closeModal}
              className="rounded-xl border border-slate-700 bg-slate-900/60 px-4 py-2 text-sm font-medium text-slate-200 transition hover:bg-slate-800 disabled:opacity-50"
            >
              Cancel
            </button>
            <button
              type="submit"
              disabled={saveMutation.isPending}
              className="inline-flex items-center gap-1.5 rounded-xl bg-sky-600 px-4 py-2 text-sm font-semibold text-white transition hover:bg-sky-500 disabled:opacity-60"
            >
              {saveMutation.isPending ? (
                <Loader2 className="h-4 w-4 animate-spin" aria-hidden="true" />
              ) : null}
              {editingRule ? 'Save Changes' : 'Add Rule'}
            </button>
          </div>
        </form>
      </ModalDialog>

      <ConfirmDialog
        open={deleteTarget !== null}
        title="Delete Watch Rule"
        description={
          deleteTarget ? (
            <span>
              Remove <strong className="text-white">{deleteTarget.name}</strong>? Existing requests
              will not be affected.
            </span>
          ) : null
        }
        confirmLabel="Delete"
        tone="danger"
        busy={deleteMutation.isPending}
        onCancel={() => setDeleteTarget(null)}
        onConfirm={() => {
          if (deleteTarget) {
            deleteMutation.mutate(deleteTarget.id);
          }
        }}
      />
    </div>
  );
}
