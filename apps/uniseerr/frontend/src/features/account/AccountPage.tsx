import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { Copy, KeyRound, Plus, Trash2 } from 'lucide-react';
import { useState } from 'react';
import { useAuth } from '../../app/AuthGate';
import { apiFetch, ApiError } from '../../core/api/client';
import type { CreatedApiKey, PersonalApiKey } from '../../core/api/types';
import { Badge } from '../../core/ui/Badge';
import { LoadingState } from '../../core/ui/LoadingState';
import { QueryErrorBanner } from '../../core/ui/QueryErrorBanner';
import { useToast } from '../../core/ui/ToastProvider';

export function AccountPage() {
  const auth = useAuth();
  const queryClient = useQueryClient();
  const { pushToast } = useToast();

  const [newKeyName, setNewKeyName] = useState('');
  const [revealedKey, setRevealedKey] = useState<{ id: string; key: string } | null>(null);

  const apiKeysQuery = useQuery({
    queryKey: ['personal-api-keys'],
    queryFn: () => apiFetch<{ items: PersonalApiKey[] }>('/api/v1/users/me/api-keys'),
  });

  const createKeyMutation = useMutation({
    mutationFn: () =>
      apiFetch<CreatedApiKey>('/api/v1/users/me/api-keys', {
        method: 'POST',
        body: JSON.stringify({ name: newKeyName.trim() }),
      }),
    onSuccess: async (created) => {
      setNewKeyName('');
      setRevealedKey({ id: created.id, key: created.key });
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
    onSuccess: async (_data, deletedId) => {
      setRevealedKey((previous) => (previous?.id === deletedId ? null : previous));
      pushToast('API key revoked', 'success');
      await queryClient.invalidateQueries({ queryKey: ['personal-api-keys'] });
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Failed to revoke API key', 'error');
    },
  });

  const apiKeys = apiKeysQuery.data?.items ?? [];

  return (
    <div className="space-y-8">
      <div>
        <h1 className="text-2xl font-bold tracking-tight text-white">Account &amp; API Keys</h1>
        <p className="mt-1 text-sm text-slate-400">
          View your UniSeerr profile and manage personal API keys. Content source accounts are
          managed directly inside each extension in Inkarr or Phonarr.
        </p>
      </div>

      {auth.user ? (
        <section className="flex flex-wrap items-center justify-between gap-4 rounded-2xl border border-slate-800/90 bg-[#141c2f] p-6">
          <div>
            <h2 className="text-lg font-semibold text-white">
              {auth.user.displayName || auth.user.username}
            </h2>
            <p className="mt-0.5 font-mono text-xs text-slate-400">@{auth.user.username}</p>
          </div>
          <div className="flex flex-wrap gap-2">
            <Badge tone={auth.user.role === 'admin' ? 'indigo' : 'neutral'}>
              {auth.user.role === 'admin' ? 'Admin' : 'User'}
            </Badge>
            <Badge tone={auth.effectiveAllowAdult ? 'rose' : 'emerald'}>
              {auth.effectiveAllowAdult ? '18+ Enabled' : 'SFW'}
            </Badge>
          </div>
        </section>
      ) : null}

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
                {revealedKey.key}
              </code>
              <button
                type="button"
                onClick={async () => {
                  if (!navigator.clipboard?.writeText) {
                    pushToast('Clipboard unavailable — copy the key manually', 'error');
                    return;
                  }
                  try {
                    await navigator.clipboard.writeText(revealedKey.key);
                    pushToast('API key copied', 'success');
                  } catch {
                    pushToast('Failed to copy API key — copy it manually', 'error');
                  }
                }}
                className="rounded-lg bg-emerald-600/30 p-2 text-emerald-100 hover:bg-emerald-600/50"
                aria-label="Copy API key"
              >
                <Copy className="h-4 w-4" />
              </button>
            </div>
          </div>
        ) : null}

        {apiKeysQuery.isLoading ? (
          <LoadingState label="Loading API keys…" className="py-6" />
        ) : apiKeysQuery.isError ? (
          <QueryErrorBanner
            error={apiKeysQuery.error}
            fallbackMessage="Unable to load API keys."
            onRetry={() => void apiKeysQuery.refetch()}
          />
        ) : apiKeys.length === 0 ? (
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
                  disabled={deleteKeyMutation.isPending}
                  onClick={() => deleteKeyMutation.mutate(apiKey.id)}
                  aria-label={`Revoke ${apiKey.name}`}
                  className="rounded-lg p-1.5 text-slate-400 hover:bg-slate-800 hover:text-rose-300 disabled:opacity-50"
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
