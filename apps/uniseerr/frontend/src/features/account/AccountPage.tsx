import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { Copy, KeyRound, Plus, Trash2 } from 'lucide-react';
import { useState } from 'react';
import { useAuth } from '../../app/AuthGate';
import { apiFetch, ApiError } from '../../core/api/client';
import type { CreatedApiKey, PersonalApiKey } from '../../core/api/types';
import { Badge } from '../../core/ui/Badge';
import { ConfirmDialog } from '../../core/ui/ConfirmDialog';
import { LoadingState } from '../../core/ui/LoadingState';
import { QueryErrorBanner } from '../../core/ui/QueryErrorBanner';
import { useToast } from '../../core/ui/ToastProvider';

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

export function AccountPage() {
  const auth = useAuth();
  const queryClient = useQueryClient();
  const { pushToast } = useToast();

  const [newKeyName, setNewKeyName] = useState('');
  const [revealedKey, setRevealedKey] = useState<{ id: string; key: string } | null>(null);
  const [revokeTarget, setRevokeTarget] = useState<PersonalApiKey | null>(null);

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
      setRevokeTarget(null);
      setRevealedKey((previous) => (previous?.id === deletedId ? null : previous));
      pushToast('API key revoked', 'success');
      await queryClient.invalidateQueries({ queryKey: ['personal-api-keys'] });
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Failed to revoke API key', 'error');
    },
  });

  const apiKeys = apiKeysQuery.data?.items ?? [];
  const user = auth.user;
  const quotaUsed = user?.quotaUsed ?? 0;
  const quotaLimit = user?.quotaLimit ?? 0;
  const isUnlimited = quotaLimit <= 0 || user?.role === 'admin';
  const quotaPercent = isUnlimited
    ? 0
    : Math.max(0, Math.min(100, Math.round((quotaUsed / quotaLimit) * 100)));
  const meterClass =
    quotaPercent >= 100 ? 'bg-rose-500' : quotaPercent >= 80 ? 'bg-amber-400' : 'bg-sky-500';

  return (
    <div className="space-y-6">
      <h1 className="text-2xl font-bold tracking-tight text-white">Account</h1>

      {user ? (
        <section className="space-y-5 rounded-2xl border border-slate-800/90 bg-[#141c2f] p-6">
          <div className="flex flex-wrap items-center justify-between gap-4">
            <div>
              <h2 className="text-lg font-semibold text-white">
                {user.displayName || user.username}
              </h2>
              <p className="mt-0.5 font-mono text-xs text-slate-400">@{user.username}</p>
            </div>
            <div className="flex flex-wrap gap-2">
              <Badge tone={user.role === 'admin' ? 'sky' : 'neutral'}>
                {user.role === 'admin' ? 'Admin' : 'User'}
              </Badge>
              <Badge tone={user.autoApprove || user.role === 'admin' ? 'sky' : 'neutral'}>
                {user.autoApprove || user.role === 'admin' ? 'Auto-Approve' : 'Requires Approval'}
              </Badge>
              <Badge tone={auth.effectiveAllowAdult ? 'rose' : 'emerald'}>
                {auth.effectiveAllowAdult ? '18+ Enabled' : 'SFW'}
              </Badge>
            </div>
          </div>

          <div className="space-y-2 border-t border-slate-800 pt-4">
            <div className="flex items-center justify-between text-xs">
              <span className="font-medium text-slate-300">Request Quota</span>
              <span className="font-semibold text-slate-100">
                {isUnlimited ? `${quotaUsed} used · Unlimited` : `${quotaUsed} / ${quotaLimit}`}
              </span>
            </div>
            {!isUnlimited ? (
              <div className="h-2 overflow-hidden rounded-full bg-slate-800">
                <div
                  className={`h-full rounded-full transition-all ${meterClass}`}
                  style={{ width: `${quotaPercent}%` }}
                />
              </div>
            ) : null}
          </div>
        </section>
      ) : null}

      <section className="space-y-4 rounded-2xl border border-slate-800/90 bg-[#141c2f] p-6">
        <div className="flex items-center gap-2">
          <KeyRound className="h-5 w-5 text-sky-300" aria-hidden="true" />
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
            className="flex-1 rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2 text-sm text-white transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
          />
          <button
            type="submit"
            disabled={createKeyMutation.isPending}
            className="inline-flex items-center justify-center gap-1.5 rounded-xl bg-sky-600 px-4 py-2 text-sm font-semibold text-white transition hover:bg-sky-500 disabled:opacity-60"
          >
            <Plus className="h-4 w-4" aria-hidden="true" />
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
                <Copy className="h-4 w-4" aria-hidden="true" />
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
            {apiKeys.map((apiKey) => {
              const createdLabel = formatTimestamp(apiKey.createdAt);
              const lastUsedLabel = formatTimestamp(apiKey.lastUsedAt);
              return (
                <div
                  key={apiKey.id}
                  className="flex flex-wrap items-center justify-between gap-3 px-4 py-3 text-sm"
                >
                  <div className="min-w-0 space-y-0.5">
                    <p className="font-medium text-white">{apiKey.name}</p>
                    <div className="flex flex-wrap items-center gap-x-3 gap-y-0.5 text-xs text-slate-400">
                      <span className="font-mono">{apiKey.prefix}…</span>
                      {createdLabel ? <span>Created {createdLabel}</span> : null}
                      {lastUsedLabel ? <span>Last used {lastUsedLabel}</span> : null}
                    </div>
                  </div>
                  <button
                    type="button"
                    disabled={deleteKeyMutation.isPending}
                    onClick={() => setRevokeTarget(apiKey)}
                    aria-label={`Revoke ${apiKey.name}`}
                    className="rounded-lg p-1.5 text-slate-400 transition hover:bg-slate-800 hover:text-rose-300 disabled:opacity-50"
                  >
                    <Trash2 className="h-4 w-4" aria-hidden="true" />
                  </button>
                </div>
              );
            })}
          </div>
        )}
      </section>

      <ConfirmDialog
        open={revokeTarget !== null}
        title="Revoke API Key"
        description={
          revokeTarget ? (
            <span>
              Revoke <strong className="text-white">{revokeTarget.name}</strong>? Any client using
              this key will immediately lose access.
            </span>
          ) : null
        }
        confirmLabel="Revoke"
        tone="danger"
        busy={deleteKeyMutation.isPending}
        onCancel={() => setRevokeTarget(null)}
        onConfirm={() => {
          if (revokeTarget) {
            deleteKeyMutation.mutate(revokeTarget.id);
          }
        }}
      />
    </div>
  );
}
