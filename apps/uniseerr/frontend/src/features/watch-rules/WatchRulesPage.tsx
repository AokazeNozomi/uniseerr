import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { AlertTriangle, Eye, Loader2, Plus, Trash2 } from 'lucide-react';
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
import { useToast } from '../../core/ui/ToastProvider';

export function WatchRulesPage() {
  const auth = useAuth();
  const queryClient = useQueryClient();
  const { pushToast } = useToast();

  const [name, setName] = useState('');
  const [mediaType, setMediaType] = useState<MediaDomain>('manga');
  const [providerId, setProviderId] = useState('');
  const [query, setQuery] = useState('');
  const [maxPages, setMaxPages] = useState(3);
  const [isAdult, setIsAdult] = useState(false);

  const rulesQuery = useQuery({
    queryKey: ['watch-rules'],
    queryFn: () => apiFetch<{ items: WatchRule[] }>('/api/v1/watch-rules'),
  });

  const createMutation = useMutation({
    mutationFn: () =>
      apiFetch<WatchRule>('/api/v1/watch-rules', {
        method: 'POST',
        body: JSON.stringify({
          name: name.trim(),
          mediaType,
          providerId: providerId.trim(),
          query: query.trim(),
          maxPages,
          isAdult: auth.effectiveAllowAdult ? isAdult : false,
        }),
      }),
    onSuccess: async () => {
      pushToast('Watch rule created', 'success');
      setName('');
      setQuery('');
      setMaxPages(3);
      setIsAdult(false);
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
          createMutation.mutate();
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
            value={maxPages}
            onChange={(event) =>
              setMaxPages(Math.min(20, Math.max(1, Number(event.target.value) || 3)))
            }
            className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white focus:border-indigo-500 focus:outline-none"
          />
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
      </form>

      {rulesQuery.isLoading ? (
        <div className="flex items-center justify-center py-12 text-slate-400">
          <Loader2 className="mr-2 h-5 w-5 animate-spin text-indigo-400" />
          Loading watch rules…
        </div>
      ) : rulesQuery.isError ? (
        <div
          role="alert"
          className="flex flex-col items-center gap-3 rounded-2xl border border-rose-500/40 bg-rose-950/30 p-8 text-center"
        >
          <AlertTriangle className="h-8 w-8 text-rose-400" />
          <p className="text-sm text-rose-100">
            {rulesQuery.error instanceof ApiError
              ? rulesQuery.error.message
              : 'Unable to load watch rules.'}
          </p>
          <button
            type="button"
            onClick={() => void rulesQuery.refetch()}
            className="rounded-xl bg-indigo-600 px-4 py-2 text-xs font-semibold text-white hover:bg-indigo-500"
          >
            Retry
          </button>
        </div>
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

              <div className="flex items-center gap-2">
                <button
                  type="button"
                  onClick={() =>
                    updateMutation.mutate({
                      id: rule.id,
                      patch: { enabled: !rule.enabled, autoPaused: false },
                    })
                  }
                  className={`rounded-xl px-3 py-1.5 text-xs font-semibold transition ${
                    rule.enabled && !rule.autoPaused
                      ? 'bg-emerald-500/20 text-emerald-200 hover:bg-emerald-500/30'
                      : 'bg-slate-800 text-slate-300 hover:bg-slate-700'
                  }`}
                >
                  {rule.autoPaused ? 'Resume' : rule.enabled ? 'Enabled' : 'Paused'}
                </button>
                <button
                  type="button"
                  onClick={() => deleteMutation.mutate(rule.id)}
                  aria-label={`Delete ${rule.name}`}
                  className="rounded-xl border border-slate-700 p-2 text-slate-400 hover:border-rose-500/50 hover:text-rose-300"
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
