import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { AlertTriangle, Eye, Plus, Trash2 } from 'lucide-react';
import { useState } from 'react';
import { useAuth } from '../../app/AuthGate';
import { apiFetch, ApiError } from '../../core/api/client';
import {
  MEDIA_DOMAINS,
  mediaDomainLabel,
  type MediaDomain,
  type WatchRule,
} from '../../core/api/types';
import { Badge } from '../../core/ui/Badge';
import { EmptyState } from '../../core/ui/EmptyState';
import { LoadingState } from '../../core/ui/LoadingState';
import { QueryErrorBanner } from '../../core/ui/QueryErrorBanner';
import { useToast } from '../../core/ui/ToastProvider';

export function WatchRulesPage() {
  const auth = useAuth();
  const queryClient = useQueryClient();
  const { pushToast } = useToast();

  const [name, setName] = useState('');
  const [mediaType, setMediaType] = useState<MediaDomain>('manga');
  const [providerId, setProviderId] = useState('');
  const [query, setQuery] = useState('');
  const [maxPagesInput, setMaxPagesInput] = useState('3');
  const [maxPagesError, setMaxPagesError] = useState<string | null>(null);
  const [isAdult, setIsAdult] = useState(false);
  const [autoRequest, setAutoRequest] = useState(false);

  const rulesQuery = useQuery({
    queryKey: ['watch-rules'],
    queryFn: () => apiFetch<{ items: WatchRule[] }>('/api/v1/watch-rules'),
  });

  const createMutation = useMutation({
    mutationFn: (maxPages: number) =>
      apiFetch<WatchRule>('/api/v1/watch-rules', {
        method: 'POST',
        body: JSON.stringify({
          name: name.trim(),
          mediaType,
          providerId: providerId.trim(),
          query: query.trim(),
          maxPages,
          isAdult: auth.effectiveAllowAdult ? isAdult : false,
          autoRequest,
        }),
      }),
    onSuccess: async () => {
      pushToast('Watch rule created', 'success');
      setName('');
      setQuery('');
      setMaxPagesInput('3');
      setMaxPagesError(null);
      setIsAdult(false);
      setAutoRequest(false);
      await queryClient.invalidateQueries({ queryKey: ['watch-rules'] });
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Unable to create rule', 'error');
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

  const deleteMutation = useMutation({
    mutationFn: (id: string) =>
      apiFetch(`/api/v1/watch-rules/${encodeURIComponent(id)}`, { method: 'DELETE' }),
    onSuccess: async () => {
      pushToast('Watch rule deleted', 'success');
      await queryClient.invalidateQueries({ queryKey: ['watch-rules'] });
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Unable to delete rule', 'error');
    },
  });

  const rules = rulesQuery.data?.items ?? [];

  return (
    <div className="space-y-6">
      <div>
        <h1 className="text-2xl font-bold tracking-tight text-white">Watch Rules</h1>
        <p className="mt-1 text-sm text-slate-400">
          Automate recurring catalog checks with safe page limits and automatic pause protection.
        </p>
      </div>

      <form
        onSubmit={(event) => {
          event.preventDefault();
          const rawPages = maxPagesInput.trim();
          const parsedPages = /^\d+$/.test(rawPages) ? Number(rawPages) : Number.NaN;
          if (!Number.isInteger(parsedPages) || parsedPages < 1 || parsedPages > 20) {
            setMaxPagesError('Max pages must be an integer between 1 and 20.');
            return;
          }
          setMaxPagesError(null);
          createMutation.mutate(parsedPages);
        }}
        className="grid gap-4 rounded-2xl border border-slate-800/90 bg-[#141c2f] p-5 md:grid-cols-6"
      >
        <div className="md:col-span-2">
          <label htmlFor="rule-name" className="mb-1 block text-xs font-medium text-slate-300">
            Rule Name
          </label>
          <input
            id="rule-name"
            required
            value={name}
            onChange={(event) => setName(event.target.value)}
            placeholder="Favorite circle releases"
            className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white focus:border-indigo-500 focus:outline-none"
          />
        </div>

        <div>
          <label htmlFor="rule-domain" className="mb-1 block text-xs font-medium text-slate-300">
            Domain
          </label>
          <select
            id="rule-domain"
            value={mediaType}
            onChange={(event) => setMediaType(event.target.value as MediaDomain)}
            className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white focus:border-indigo-500 focus:outline-none"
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
            Provider
          </label>
          <input
            id="rule-provider"
            required
            value={providerId}
            onChange={(event) => setProviderId(event.target.value)}
            placeholder="Provider ID"
            className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white focus:border-indigo-500 focus:outline-none"
          />
        </div>

        <div>
          <label htmlFor="rule-max-pages" className="mb-1 block text-xs font-medium text-slate-300">
            Max Pages
          </label>
          <input
            id="rule-max-pages"
            type="number"
            min={1}
            max={20}
            value={maxPagesInput}
            onChange={(event) => {
              setMaxPagesInput(event.target.value);
              if (maxPagesError) {
                setMaxPagesError(null);
              }
            }}
            onBlur={() => {
              const rawPages = maxPagesInput.trim();
              if (rawPages.length === 0) {
                setMaxPagesError('Max pages must be an integer between 1 and 20.');
                return;
              }
              const parsedPages = /^\d+$/.test(rawPages) ? Number(rawPages) : Number.NaN;
              if (!Number.isInteger(parsedPages) || parsedPages < 1 || parsedPages > 20) {
                setMaxPagesError('Max pages must be an integer between 1 and 20.');
              }
            }}
            className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white focus:border-indigo-500 focus:outline-none"
          />
          {maxPagesError ? (
            <p role="alert" className="mt-1 text-xs text-rose-300">
              {maxPagesError}
            </p>
          ) : null}
        </div>

        <div className="flex items-end">
          <button
            type="submit"
            disabled={createMutation.isPending}
            className="inline-flex w-full items-center justify-center gap-1.5 rounded-xl bg-indigo-600 px-4 py-2 text-sm font-semibold text-white transition hover:bg-indigo-500 disabled:opacity-60"
          >
            <Plus className="h-4 w-4" />
            Add Rule
          </button>
        </div>

        <div className="md:col-span-4">
          <label htmlFor="rule-query" className="mb-1 block text-xs font-medium text-slate-300">
            Search Query
          </label>
          <input
            id="rule-query"
            required
            value={query}
            onChange={(event) => setQuery(event.target.value)}
            placeholder="Artist, circle, tag, or keyword…"
            className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white focus:border-indigo-500 focus:outline-none"
          />
        </div>

        {auth.effectiveAllowAdult ? (
          <label className="flex items-center gap-2 self-end pb-2 text-sm text-slate-200 md:col-span-2">
            <input
              type="checkbox"
              checked={isAdult}
              onChange={(event) => setIsAdult(event.target.checked)}
              className="h-4 w-4 rounded border-slate-600 bg-[#0b0f19] accent-rose-500"
            />
            Include 18+ results
          </label>
        ) : null}

        <label className="flex items-center gap-2 self-end pb-2 text-sm text-slate-200 md:col-span-2">
          <input
            type="checkbox"
            checked={autoRequest}
            onChange={(event) => setAutoRequest(event.target.checked)}
            className="h-4 w-4 rounded border-slate-600 bg-[#0b0f19] accent-indigo-500"
          />
          Auto-request new matches
        </label>
      </form>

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
          description="Create a watch rule above to automatically monitor new releases."
        />
      ) : (
        <div className="space-y-3">
          {rules.map((rule) => (
            <div
              key={rule.id}
              className="flex flex-col gap-3 rounded-2xl border border-slate-800/90 bg-[#141c2f] p-4 sm:flex-row sm:items-center sm:justify-between"
            >
              <div className="space-y-1.5">
                <div className="flex flex-wrap items-center gap-2">
                  <h2 className="font-semibold text-white">{rule.name}</h2>
                  <Badge tone="neutral">{mediaDomainLabel(rule.mediaType)}</Badge>
                  <Badge tone="indigo">{rule.providerId.toUpperCase()}</Badge>
                  <Badge tone="neutral">maxPages: {rule.maxPages}</Badge>
                  {rule.autoRequest ? <Badge tone="indigo">Auto-Request</Badge> : null}
                  {auth.effectiveAllowAdult && rule.isAdult ? <Badge tone="rose">18+</Badge> : null}
                  {rule.autoPaused ? (
                    <Badge tone="amber">
                      <AlertTriangle className="h-3 w-3" />
                      Auto-Paused
                    </Badge>
                  ) : null}
                </div>
                <p className="text-xs text-slate-400">Query: {rule.query}</p>
                {rule.autoPaused && rule.autoPauseReason ? (
                  <p className="text-xs text-amber-200/90">{rule.autoPauseReason}</p>
                ) : null}
              </div>

              <div className="flex flex-wrap items-center gap-2">
                <button
                  type="button"
                  disabled={updateMutation.isPending || deleteMutation.isPending}
                  onClick={() =>
                    updateMutation.mutate({
                      id: rule.id,
                      patch: { autoRequest: !rule.autoRequest },
                    })
                  }
                  className={`rounded-xl px-3 py-1.5 text-xs font-semibold transition disabled:opacity-50 ${
                    rule.autoRequest
                      ? 'bg-indigo-500/25 text-indigo-200 hover:bg-indigo-500/35'
                      : 'border border-slate-700 bg-slate-900/70 text-slate-300 hover:bg-slate-800'
                  }`}
                >
                  {rule.autoRequest ? 'Disable Auto-Request' : 'Enable Auto-Request'}
                </button>
                <button
                  type="button"
                  disabled={updateMutation.isPending || deleteMutation.isPending}
                  onClick={() =>
                    updateMutation.mutate({
                      id: rule.id,
                      patch: { enabled: !rule.enabled, autoPaused: false },
                    })
                  }
                  className={`rounded-xl px-3 py-1.5 text-xs font-semibold transition disabled:opacity-50 ${
                    rule.enabled && !rule.autoPaused
                      ? 'bg-emerald-500/20 text-emerald-200 hover:bg-emerald-500/30'
                      : 'bg-slate-800 text-slate-300 hover:bg-slate-700'
                  }`}
                >
                  {rule.autoPaused ? 'Resume' : rule.enabled ? 'Enabled' : 'Paused'}
                </button>
                <button
                  type="button"
                  disabled={updateMutation.isPending || deleteMutation.isPending}
                  onClick={() => deleteMutation.mutate(rule.id)}
                  aria-label={`Delete ${rule.name}`}
                  className="rounded-xl border border-slate-700 p-2 text-slate-400 hover:border-rose-500/50 hover:text-rose-300 disabled:opacity-50"
                >
                  <Trash2 className="h-4 w-4" />
                </button>
              </div>
            </div>
          ))}
        </div>
      )}
    </div>
  );
}
