import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import {
  CheckCircle2,
  Copy,
  KeyRound,
  Loader2,
  Plus,
  ShoppingBag,
  Trash2,
  XCircle,
} from 'lucide-react';
import { useState } from 'react';
import { useAuth } from '../../app/AuthGate';
import { apiFetch, ApiError } from '../../core/api/client';
import {
  mediaDomainLabel,
  type CreatedApiKey,
  type DLsitePurchase,
  type DLsiteSessionStatus,
  type PersonalApiKey,
} from '../../core/api/types';
import { AvailabilityBadge, Badge } from '../../core/ui/Badge';
import { EmptyState } from '../../core/ui/EmptyState';
import { useToast } from '../../core/ui/ToastProvider';

export function AccountPage() {
  const auth = useAuth();
  const queryClient = useQueryClient();
  const { pushToast } = useToast();

  const [cookieInput, setCookieInput] = useState('');
  const [newKeyName, setNewKeyName] = useState('');
  const [revealedKey, setRevealedKey] = useState<string | null>(null);

  const sessionQuery = useQuery({
    queryKey: ['dlsite-session'],
    queryFn: () => apiFetch<DLsiteSessionStatus>('/api/v1/users/me/dlsite/session'),
  });

  const purchasesQuery = useQuery({
    queryKey: ['dlsite-purchases'],
    enabled: sessionQuery.data?.connected === true,
    queryFn: () => apiFetch<{ items: DLsitePurchase[] }>('/api/v1/dlsite/purchases'),
  });

  const apiKeysQuery = useQuery({
    queryKey: ['personal-api-keys'],
    queryFn: () => apiFetch<{ items: PersonalApiKey[] }>('/api/v1/users/me/api-keys'),
  });

  const saveSessionMutation = useMutation({
    mutationFn: () =>
      apiFetch<DLsiteSessionStatus>('/api/v1/users/me/dlsite/session', {
        method: 'PUT',
        body: JSON.stringify({ cookie: cookieInput.trim() }),
      }),
    onSuccess: async () => {
      setCookieInput('');
      pushToast('DLsite session saved and synced to Inkarr & Phonarr', 'success');
      await queryClient.invalidateQueries({ queryKey: ['dlsite-session'] });
      await queryClient.invalidateQueries({ queryKey: ['dlsite-purchases'] });
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Failed to save session', 'error');
    },
  });

  const clearSessionMutation = useMutation({
    mutationFn: () => apiFetch('/api/v1/users/me/dlsite/session', { method: 'DELETE' }),
    onSuccess: async () => {
      pushToast('DLsite session removed', 'success');
      await queryClient.invalidateQueries({ queryKey: ['dlsite-session'] });
      await queryClient.invalidateQueries({ queryKey: ['dlsite-purchases'] });
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Failed to clear session', 'error');
    },
  });

  const createKeyMutation = useMutation({
    mutationFn: () =>
      apiFetch<CreatedApiKey>('/api/v1/users/me/api-keys', {
        method: 'POST',
        body: JSON.stringify({ name: newKeyName.trim() }),
      }),
    onSuccess: async (created) => {
      setNewKeyName('');
      setRevealedKey(created.key);
      pushToast('API key created — copy it now, it will not be shown again', 'success');
      await queryClient.invalidateQueries({ queryKey: ['personal-api-keys'] });
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Failed to create API key', 'error');
    },
  });

  const deleteKeyMutation = useMutation({
    mutationFn: (id: string) =>
      apiFetch(`/api/v1/users/me/api-keys/${encodeURIComponent(id)}`, { method: 'DELETE' }),
    onSuccess: async () => {
      pushToast('API key revoked', 'success');
      await queryClient.invalidateQueries({ queryKey: ['personal-api-keys'] });
    },
  });

  const session = sessionQuery.data;
  const purchases = purchasesQuery.data?.items ?? [];
  const apiKeys = apiKeysQuery.data?.items ?? [];

  return (
    <div className="space-y-8">
      <div>
        <h1 className="text-2xl font-bold tracking-tight text-white">Account &amp; DLsite Session</h1>
        <p className="mt-1 text-sm text-slate-400">
          Manage your personal DLsite session (synced automatically to Inkarr &amp; Phonarr), browse
          purchased works, and manage personal API keys.
        </p>
      </div>

      <section className="space-y-4 rounded-2xl border border-slate-800/90 bg-[#141c2f] p-6">
        <div className="flex flex-wrap items-center justify-between gap-3">
          <div>
            <h2 className="text-lg font-semibold text-white">Personal DLsite Session</h2>
            <p className="text-xs text-slate-400">
              Stored once in UniSeerr under <code className="rounded bg-slate-800 px-1">/config</code>{' '}
              with <code className="rounded bg-slate-800 px-1">0600</code> file isolation and synced
              to configured Inkarr and Phonarr instances.
            </p>
          </div>
          {session?.connected ? (
            <Badge tone="emerald">
              <CheckCircle2 className="h-3 w-3" />
              Connected
            </Badge>
          ) : (
            <Badge tone="neutral">Not Connected</Badge>
          )}
        </div>

        <form
          onSubmit={(event) => {
            event.preventDefault();
            saveSessionMutation.mutate();
          }}
          className="space-y-3"
        >
          <label htmlFor="dlsite-cookie" className="block text-xs font-medium text-slate-300">
            DLsite Session Cookie (write-only)
          </label>
          <textarea
            id="dlsite-cookie"
            rows={3}
            required
            value={cookieInput}
            onChange={(event) => setCookieInput(event.target.value)}
            placeholder={
              session?.connected
                ? `Session stored (${session.cookieHint ?? 'hidden'}) — paste a new cookie to rotate`
                : 'Paste your DLsite session cookie header value…'
            }
            className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2.5 font-mono text-xs text-white placeholder-slate-500 focus:border-indigo-500 focus:outline-none"
          />
          <div className="flex flex-wrap gap-2">
            <button
              type="submit"
              disabled={saveSessionMutation.isPending || cookieInput.trim().length === 0}
              className="inline-flex items-center gap-2 rounded-xl bg-indigo-600 px-4 py-2 text-sm font-semibold text-white transition hover:bg-indigo-500 disabled:opacity-60"
            >
              {saveSessionMutation.isPending ? <Loader2 className="h-4 w-4 animate-spin" /> : null}
              Save &amp; Sync Session
            </button>
            {session?.connected ? (
              <button
                type="button"
                disabled={clearSessionMutation.isPending}
                onClick={() => clearSessionMutation.mutate()}
                className="rounded-xl border border-rose-500/40 px-4 py-2 text-sm font-medium text-rose-200 transition hover:bg-rose-950/40"
              >
                Disconnect
              </button>
            ) : null}
          </div>
        </form>

        {session && session.syncedInstances.length > 0 ? (
          <div className="space-y-2 border-t border-slate-800 pt-4">
            <h3 className="text-xs font-semibold uppercase tracking-wider text-slate-400">
              Instance Sync Status
            </h3>
            <div className="grid gap-2 sm:grid-cols-2">
              {session.syncedInstances.map((target) => (
                <div
                  key={target.instanceId}
                  className="flex items-center justify-between rounded-xl border border-slate-800 bg-[#0b0f19] px-3.5 py-2 text-xs"
                >
                  <div>
                    <p className="font-medium text-white">{target.instanceName}</p>
                    <p className="uppercase text-slate-500">{target.kind}</p>
                  </div>
                  {target.synced ? (
                    <span className="inline-flex items-center gap-1 text-emerald-300">
                      <CheckCircle2 className="h-3.5 w-3.5" />
                      Synced
                    </span>
                  ) : (
                    <span className="inline-flex items-center gap-1 text-amber-300">
                      <XCircle className="h-3.5 w-3.5" />
                      {target.message ?? 'Pending'}
                    </span>
                  )}
                </div>
              ))}
            </div>
          </div>
        ) : null}
      </section>

      <section className="space-y-4">
        <div className="flex items-center justify-between">
          <h2 className="text-lg font-semibold text-white">Purchased DLsite Library</h2>
          {session?.connected ? (
            <button
              type="button"
              onClick={() => void purchasesQuery.refetch()}
              className="rounded-xl border border-slate-700 bg-[#141c2f] px-3 py-1.5 text-xs font-medium text-slate-200 hover:bg-slate-800"
            >
              Refresh Purchases
            </button>
          ) : null}
        </div>

        {!session?.connected ? (
          <EmptyState
            icon={ShoppingBag}
            title="Connect your DLsite session"
            description="Import your session cookie above to browse purchased works and sync them to Inkarr and Phonarr."
          />
        ) : purchasesQuery.isLoading ? (
          <div className="flex items-center justify-center py-10 text-slate-400">
            <Loader2 className="mr-2 h-5 w-5 animate-spin text-indigo-400" />
            Loading purchased works…
          </div>
        ) : purchases.length === 0 ? (
          <EmptyState
            icon={ShoppingBag}
            title="No purchased works found"
            description="No accessible items were returned for the connected DLsite account."
          />
        ) : (
          <div className="grid gap-3 sm:grid-cols-2 lg:grid-cols-3">
            {purchases.map((work) => (
              <div
                key={work.workId}
                className="flex flex-col justify-between gap-2 rounded-xl border border-slate-800 bg-[#141c2f] p-4"
              >
                <div className="space-y-1">
                  <div className="flex flex-wrap items-center gap-1.5">
                    <Badge tone="indigo">{work.workId}</Badge>
                    <Badge tone="neutral">{mediaDomainLabel(work.mediaType)}</Badge>
                    {auth.effectiveAllowAdult && work.isAdult ? <Badge tone="rose">18+</Badge> : null}
                    <AvailabilityBadge status={work.availabilityStatus} />
                  </div>
                  <p className="line-clamp-2 text-sm font-semibold text-white">{work.title}</p>
                  {work.circle ? <p className="text-xs text-slate-400">{work.circle}</p> : null}
                </div>
              </div>
            ))}
          </div>
        )}
      </section>

      <section className="space-y-4 rounded-2xl border border-slate-800/90 bg-[#141c2f] p-6">
        <div className="flex items-center gap-2">
          <KeyRound className="h-5 w-5 text-indigo-300" />
          <h2 className="text-lg font-semibold text-white">Personal API Keys</h2>
        </div>

        <form
          onSubmit={(event) => {
            event.preventDefault();
            createKeyMutation.mutate();
          }}
          className="flex flex-col gap-3 sm:flex-row"
        >
          <input
            type="text"
            required
            value={newKeyName}
            onChange={(event) => setNewKeyName(event.target.value)}
            placeholder="Key label (e.g. Home Assistant)"
            className="flex-1 rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2 text-sm text-white focus:border-indigo-500 focus:outline-none"
          />
          <button
            type="submit"
            disabled={createKeyMutation.isPending}
            className="inline-flex items-center justify-center gap-1.5 rounded-xl bg-indigo-600 px-4 py-2 text-sm font-semibold text-white hover:bg-indigo-500 disabled:opacity-60"
          >
            <Plus className="h-4 w-4" />
            Create Key
          </button>
        </form>

        {revealedKey ? (
          <div className="rounded-xl border border-emerald-500/40 bg-emerald-950/30 p-4 text-sm text-emerald-100">
            <p className="font-medium">Copy your new API key now — it will not be shown again:</p>
            <div className="mt-2 flex items-center gap-2">
              <code className="flex-1 overflow-x-auto rounded-lg bg-black/40 px-3 py-2 font-mono text-xs">
                {revealedKey}
              </code>
              <button
                type="button"
                onClick={() => {
                  void navigator.clipboard?.writeText(revealedKey);
                  pushToast('API key copied', 'success');
                }}
                className="rounded-lg bg-emerald-600/30 p-2 text-emerald-100 hover:bg-emerald-600/50"
                aria-label="Copy API key"
              >
                <Copy className="h-4 w-4" />
              </button>
            </div>
          </div>
        ) : null}

        {apiKeys.length === 0 ? (
          <p className="text-sm text-slate-400">No personal API keys created yet.</p>
        ) : (
          <div className="divide-y divide-slate-800 rounded-xl border border-slate-800 bg-[#0b0f19]">
            {apiKeys.map((apiKey) => (
              <div key={apiKey.id} className="flex items-center justify-between gap-3 px-4 py-3 text-sm">
                <div>
                  <p className="font-medium text-white">{apiKey.name}</p>
                  <p className="font-mono text-xs text-slate-400">{apiKey.prefix}…</p>
                </div>
                <button
                  type="button"
                  onClick={() => deleteKeyMutation.mutate(apiKey.id)}
                  aria-label={`Revoke ${apiKey.name}`}
                  className="rounded-lg p-1.5 text-slate-400 hover:bg-slate-800 hover:text-rose-300"
                >
                  <Trash2 className="h-4 w-4" />
                </button>
              </div>
            ))}
          </div>
        )}
      </section>
    </div>
  );
}
