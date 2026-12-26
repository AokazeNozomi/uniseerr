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
  type ProviderPurchase,
  type ProviderSessionStatus,
  type PersonalApiKey,
} from '../../core/api/types';
import { AvailabilityBadge, Badge } from '../../core/ui/Badge';
import { EmptyState } from '../../core/ui/EmptyState';
import { useToast } from '../../core/ui/ToastProvider';

export function AccountPage() {
  const auth = useAuth();
  const queryClient = useQueryClient();
  const { pushToast } = useToast();

  const [draft, setDraft] = useState({ providerId: '', cookie: '' });
  const [newKeyName, setNewKeyName] = useState('');
  const [revealedKey, setRevealedKey] = useState<string | null>(null);

  const [signingIn, setSigningIn] = useState(false);
  const [selected, setSelected] = useState('');
  const providers = useQuery({
    queryKey: ['session-providers'],
    queryFn: () => apiFetch<{ items: { id: string; name: string; loginOrigin?: string; localSession?: boolean; verifiedSync?: boolean; accountUnavailable?: string; fulfillmentUnavailable?: string; capabilities?: string[] }[] }>('/api/v1/users/me/providers'),
  });
  const choices = providers.data?.items ?? [];
  const providerId = choices.find(item => item.id === selected)?.id ?? choices[0]?.id;
  const provider = choices.find(item => item.id === providerId);
  const unavailable = provider?.accountUnavailable;
  const localSession = provider?.localSession === true;
  const canBrowse = !unavailable && (provider?.capabilities?.includes('purchases') ?? true);
  const cookieInput = draft.providerId === providerId ? draft.cookie : '';
  const setCookieInput = (cookie: string) => setDraft({ providerId: providerId ?? '', cookie });
  const providerPath = '/api/v1/users/me/providers/' + encodeURIComponent(providerId ?? '');
  const sessionQuery = useQuery({
    enabled: Boolean(providerId),
    queryKey: ['provider-session', providerId],
    queryFn: () => apiFetch<ProviderSessionStatus>(providerPath + '/session'),
  });

  const purchasesQuery = useQuery({
    queryKey: ['provider-purchases', providerId],
    enabled: canBrowse && sessionQuery.data?.connected === true,
    queryFn: () => apiFetch<{ items: ProviderPurchase[] }>(providerPath + '/purchases'),
  });

  const apiKeysQuery = useQuery({
    queryKey: ['personal-api-keys'],
    queryFn: () => apiFetch<{ items: PersonalApiKey[] }>('/api/v1/users/me/api-keys'),
  });

  const saveSessionMutation = useMutation({
    mutationFn: (options?: { downloadInstanceId?: string; downloads?: boolean }) =>
      apiFetch<ProviderSessionStatus>(providerPath + '/session', {
        method: 'PUT',
        body: JSON.stringify(
          options?.downloadInstanceId
            ? options.downloads === undefined
              ? { downloadInstanceId: options.downloadInstanceId }
              : { downloadInstanceId: options.downloadInstanceId, downloads: options.downloads }
            : provider?.verifiedSync
              ? { sync: true }
              : { cookie: cookieInput.trim() },
        ),
      }),
    onSuccess: async (result, options) => {
      setCookieInput('');
      const targetId = options?.downloadInstanceId;
      const partial = targetId
        ? options?.downloads === false
          ? !result.syncedInstances.some(target => target.instanceId === targetId && target.synced && !target.downloads)
          : !result.syncedInstances.some(target => target.instanceId === targetId && target.downloads)
        : result.syncedInstances?.some((target) => !target.synced);
      if (partial) pushToast('Some instances could not verify the session. Check Instance Sync Status.', 'error');
      else pushToast(provider?.verifiedSync ? 'Provider session synced' : 'Provider session saved', 'success');
      await queryClient.invalidateQueries({ queryKey: ['provider-session', providerId] });
      await queryClient.invalidateQueries({ queryKey: ['provider-purchases', providerId] });
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Failed to save session', 'error');
    },
  });

  const clearSessionMutation = useMutation({
    mutationFn: () => apiFetch(providerPath + '/session', { method: 'DELETE' }),
    onSuccess: async () => {
      queryClient.removeQueries({ queryKey: ['provider-purchases', providerId] });
      pushToast('Local session removed', 'success');
      await queryClient.invalidateQueries({ queryKey: ['provider-session', providerId] });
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
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Failed to revoke API key', 'error');
    },
  });

  const session = sessionQuery.data;
  const purchases = purchasesQuery.data?.items ?? [];
  const apiKeys = apiKeysQuery.data?.items ?? [];

  return (
    <div className="space-y-8">
      <div>
        <h1 className="text-2xl font-bold tracking-tight text-white">Account &amp; Provider Session</h1>
        <p className="mt-1 text-sm text-slate-400">
          Manage your personal provider session, browse
          purchased works, and manage personal API keys.
        </p>
      </div>

      <section className="space-y-4 rounded-2xl border border-slate-800/90 bg-[#141c2f] p-6">
        <div className="flex flex-wrap items-center justify-between gap-3">
          <div>
            <h2 className="text-lg font-semibold text-white">Personal provider session</h2>
            <p className="text-xs text-slate-400">
              Stored once in UniSeerr under <code className="rounded bg-slate-800 px-1">/config</code>{' '}
              with <code className="rounded bg-slate-800 px-1">0600</code> file isolation.
              {provider?.verifiedSync ? ' Sign-in stays local until you choose to sync purchase access with the instances listed below.'
                : localSession ? ' This session stays in UniSeerr and is used only to read purchases.'
                : !unavailable && ' Synced to configured Inkarr and Phonarr instances.'}
            </p>
          </div>
          {(unavailable || localSession) && session?.saved && !session.connected ? (
            <Badge tone="neutral">Saved · unavailable</Badge>
          ) : session?.connected ? (
            <Badge tone="emerald">
              <CheckCircle2 className="h-3 w-3" />
              Connected
            </Badge>
          ) : (
            <Badge tone="neutral">Not Connected</Badge>
          )}
        </div>

          <label className="block text-sm text-slate-300">
            Provider
            <select className="ml-2 rounded-lg bg-slate-900 p-2" value={providerId ?? ''}
              disabled={signingIn || saveSessionMutation.isPending || clearSessionMutation.isPending || !choices.length}
              onChange={event => { setCookieInput(''); setSelected(event.target.value); }}>
              {!choices.length && <option value="">No session providers available</option>}
              {choices.map(item => <option key={item.id} value={item.id}>{item.name}</option>)}
            </select>
          </label>
        {unavailable && (
          <div className="space-y-3 rounded-xl border border-amber-500/40 p-4 text-sm text-amber-200">
            <p role="status">{unavailable}</p>
            {session?.saved && (
              <button type="button" disabled={clearSessionMutation.isPending}
                onClick={() => clearSessionMutation.mutate()}
                className="rounded-lg border border-amber-500/50 px-3 py-2 disabled:opacity-60">
                Remove saved session
              </button>
            )}
          </div>
        )}
        {!unavailable && provider?.fulfillmentUnavailable && (
          <p className="text-sm text-amber-200">{provider.fulfillmentUnavailable}</p>
        )}
        {!unavailable && provider?.loginOrigin && (
          <ProviderSignIn key={provider.id} name={provider.name} origin={provider.loginOrigin} localSession={localSession}
            path={providerPath} busy={signingIn || saveSessionMutation.isPending || clearSessionMutation.isPending}
            setBusy={setSigningIn} connected={async () => {
              setCookieInput('');
              pushToast('Provider sign-in verified', 'success');
              queryClient.removeQueries({ queryKey: ['provider-purchases', providerId] });
              await queryClient.invalidateQueries({ queryKey: ['provider-session', providerId] });
              await queryClient.invalidateQueries({ queryKey: ['provider-purchases', providerId] });
            }} />
        )}
        {session?.revocationPending && (
          <p role="alert" className="text-sm text-amber-200">A receiving app has not confirmed disconnect. Retry when it is available.</p>
        )}
        {localSession && (session?.saved || session?.revocationPending) && (
          <button type="button" disabled={signingIn || saveSessionMutation.isPending || clearSessionMutation.isPending}
            onClick={() => clearSessionMutation.mutate()}
            className="rounded-xl border border-rose-500/40 px-4 py-2 text-sm font-medium text-rose-200 disabled:opacity-60">
            {session.connected ? 'Disconnect' : session.revocationPending && !session.saved ? 'Retry disconnect' : 'Remove saved session'}
          </button>
        )}
        {!localSession && !unavailable && provider && <form
          onSubmit={(event) => {
            event.preventDefault();
            if (providerId && cookieInput.trim()) saveSessionMutation.mutate();
          }}
          className="space-y-3"
        >
          <label htmlFor="provider-cookie" className="block text-xs font-medium text-slate-300">
            Provider Session Cookie (write-only)
          </label>
          <textarea
            id="provider-cookie"
            disabled={signingIn || !providerId || saveSessionMutation.isPending}
            rows={3}
            required
            value={cookieInput}
            onChange={(event) => setCookieInput(event.target.value)}
            placeholder={
              session?.connected
                ? `Session stored (${session.cookieHint ?? 'hidden'}) — paste a new cookie to rotate`
                : 'Paste your provider session cookie header value…'
            }
            className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2.5 font-mono text-xs text-white placeholder-slate-500 focus:border-indigo-500 focus:outline-none"
          />
          <div className="flex flex-wrap gap-2">
            <button
              type="submit"
              disabled={signingIn || !providerId || saveSessionMutation.isPending || cookieInput.trim().length === 0}
              className="inline-flex items-center gap-2 rounded-xl bg-indigo-600 px-4 py-2 text-sm font-semibold text-white transition hover:bg-indigo-500 disabled:opacity-60"
            >
              {saveSessionMutation.isPending ? <Loader2 className="h-4 w-4 animate-spin" /> : null}
              Save &amp; Sync Session
            </button>
            {session?.connected ? (
              <button
                type="button"
                disabled={signingIn || clearSessionMutation.isPending}
                onClick={() => clearSessionMutation.mutate()}
                className="rounded-xl border border-rose-500/40 px-4 py-2 text-sm font-medium text-rose-200 transition hover:bg-rose-950/40"
              >
                Disconnect
              </button>
            ) : null}
          </div>
        </form>}

        {!unavailable && session && session.syncedInstances.length > 0 ? (
          <div className="space-y-2 border-t border-slate-800 pt-4">
            <h3 className="text-xs font-semibold uppercase tracking-wider text-slate-400">
              Instance Sync Status
            </h3>
            {provider?.verifiedSync && session.connected && (
              <button type="button" disabled={signingIn || saveSessionMutation.isPending || clearSessionMutation.isPending}
                onClick={() => saveSessionMutation.mutate()}
                className="rounded-xl bg-sky-600 px-4 py-2 text-sm font-medium text-white disabled:opacity-60">
                {saveSessionMutation.isPending ? 'Verifying…' : 'Sync purchase access'}
              </button>
            )}
            {session.connected && session.downloadGrant !== undefined && (
              <p className="text-xs text-slate-400">{session.downloadGrant
                ? 'Allow downloads shares your storefront session with that instance so it can retrieve purchased originals. Sync purchase access refreshes all listed instances while preserving existing download permissions.'
                : 'Sign in again to authorize original downloads.'}</p>
            )}
            <div className="grid gap-2 sm:grid-cols-2">
              {session.syncedInstances.map((target) => (
                <div
                  key={target.instanceId}
                  className="flex items-center justify-between rounded-xl border border-slate-800 bg-[#0b0f19] px-3.5 py-2 text-xs"
                >
                  <div>
                    <p className="font-medium text-white">{target.instanceName}</p>
                    <p className="uppercase text-slate-500">{target.kind}</p>
                    {session.connected && target.downloads ? (
                      <button type="button" className="mt-2 text-slate-300 underline disabled:opacity-50"
                        disabled={signingIn || saveSessionMutation.isPending || clearSessionMutation.isPending}
                        onClick={() => saveSessionMutation.mutate({ downloadInstanceId: target.instanceId, downloads: false })}>
                        Switch to read-only
                      </button>
                    ) : session.connected && session.downloadGrant && !target.downloads ? (
                      <button type="button" className="mt-2 text-sky-300 underline disabled:opacity-50"
                        disabled={signingIn || saveSessionMutation.isPending || clearSessionMutation.isPending}
                        onClick={() => saveSessionMutation.mutate({ downloadInstanceId: target.instanceId })}>
                        Allow downloads
                      </button>
                    ) : null}
                  </div>
                  {target.synced ? (
                    <span className="inline-flex items-center gap-1 text-emerald-300">
                      <CheckCircle2 className="h-3.5 w-3.5" />
                      {target.downloads ? 'Downloads allowed' : 'Synced'}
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

      {canBrowse && <section className="space-y-4">
        <div className="flex items-center justify-between">
          <h2 className="text-lg font-semibold text-white">Purchased works</h2>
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
            title="Connect your provider account"
            description={localSession ? "Sign in above to browse your purchased works." : "Connect above to browse purchased works and sync your session to Inkarr and Phonarr."}
          />
        ) : purchasesQuery.isLoading ? (
          <div className="flex items-center justify-center py-10 text-slate-400">
            <Loader2 className="mr-2 h-5 w-5 animate-spin text-indigo-400" />
            Loading purchased works…
          </div>
        ) : purchasesQuery.isError ? (
          <p role="alert" className="text-sm text-amber-200">Could not load purchases. Check your session and try again.</p>
        ) : purchases.length === 0 ? (
          <EmptyState
            icon={ShoppingBag}
            title="No purchased works found"
            description="No accessible items were returned for the connected provider account."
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
      </section>}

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

function ProviderSignIn({ name, origin, path, busy, setBusy, connected, localSession }: {
  name: string; origin: string; path: string; busy: boolean; localSession: boolean;
  setBusy: (busy: boolean) => void; connected: () => Promise<void>;
}) {
  const [challenge, setChallenge] = useState('');
  const [error, setError] = useState('');
  const field = 'mt-1 block w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-white';
  if (!window.isSecureContext && !['localhost', '127.0.0.1'].includes(window.location.hostname)) {
    return <p role="alert">Open UniSeerr over HTTPS to sign in to {name}.</p>;
  }
  return (
    <form className="space-y-3 rounded-xl border border-slate-700 bg-slate-900/50 p-4 text-sm text-slate-300"
      onSubmit={async event => {
        event.preventDefault();
        if (busy) return;
        const form = event.currentTarget;
        const data = new FormData(form);
        form.reset();
        setBusy(true);
        setError('');
        try {
          const result = await apiFetch<ProviderSessionStatus | { challenge: string }>(path + '/login', {
            method: 'POST',
            body: JSON.stringify(challenge ? { challenge, code: data.get('code') }
              : { username: data.get('username'), password: data.get('password') }),
          });
          if ('challenge' in result) setChallenge(result.challenge);
          else {
            setChallenge('');
            await connected();
          }
        } catch (reason) {
          setChallenge('');
          if (reason instanceof ApiError && reason.code === 'provider_browser_required') {
            setError(localSession ? name + ' requires browser verification. This sign-in method cannot complete it.'
              : name + ' requires browser verification. Sign in on the provider website and import your session below.');
          } else if (reason instanceof ApiError && reason.code === 'provider_login_incomplete') {
            setError('Sign-in failed or additional verification is required. Check your details on the provider website.');
          } else if (reason instanceof ApiError && reason.code === 'provider_session_rejected') {
            setError('Could not verify purchase access. Your previous session was preserved.');
          } else if (reason instanceof ApiError && reason.code === 'provider_redirect_denied') {
            setError('UniSeerr stopped sign-in because the provider returned a redirect outside its security policy.');
          } else if (reason instanceof ApiError && reason.code === 'provider_login_form_unavailable') {
            setError('UniSeerr could not read the provider’s sign-in form. Check the provider website.');
          } else if (reason instanceof ApiError && reason.status === 429) {
            setError('Too many requests. Wait before signing in again.');
          } else if (reason instanceof ApiError && reason.status >= 500) {
            setError('UniSeerr could not complete sign-in with the provider. Try again later.');
          } else {
            setError('Sign-in failed. Check your details and start again.');
          }
        } finally {
          setBusy(false);
        }
      }}>
      <h3 className="font-semibold text-white">Sign in to {name}</h3>
      {challenge ? (
        <label className="block">Verification code
          <input key="code" className={field} autoComplete="one-time-code" name="code" required disabled={busy} />
          <span className="text-xs">Enter the code from {name} within five minutes.</span>
        </label>
      ) : <>
        <p className="text-xs">UniSeerr sends your credentials to {origin}. {localSession
          ? 'Only the verified session is saved. This sign-in method cannot complete two-factor verification.'
          : 'Only the verified session is saved and synced.'}</p>
        <label className="block">Login ID or email
          <input className={field} name="username" autoComplete="username" required disabled={busy} />
        </label>
        <label className="block">Password
          <input className={field} name="password" type="password" autoComplete="current-password" required disabled={busy} />
        </label>
      </>}
      {error && <p role="alert" className="text-amber-300">{error}</p>}
      <button type="submit" disabled={busy} className="rounded-xl bg-indigo-600 px-4 py-2 font-semibold text-white disabled:opacity-60">
        {busy ? 'Please wait...' : challenge ? 'Verify code' : 'Sign in'}
      </button>
      {challenge && <button type="button" className="ml-4" disabled={busy} onClick={() => setChallenge('')}>Start over</button>}
    </form>
  );
}
