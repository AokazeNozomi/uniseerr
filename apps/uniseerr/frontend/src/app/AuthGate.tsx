import { useQuery, useQueryClient, type QueryClient } from '@tanstack/react-query';
import { KeyRound, Loader2, LogIn, RefreshCw, ShieldAlert, Sparkles } from 'lucide-react';
import { createContext, useCallback, useContext, useEffect, useRef, useState } from 'react';
import { useLocation, useSearchParams } from 'react-router-dom';
import { getAuthStatus, loginLocal, setupAdmin } from '../core/api/auth';
import { ApiError } from '../core/api/client';
import { queryKeys } from '../core/api/queryKeys';
import type { AuthStatus } from '../core/api/types';

const AuthContext = createContext<AuthStatus | null>(null);
const SessionResetContext = createContext<(() => Promise<void>) | null>(null);
const inFlightSessionResets = new WeakMap<QueryClient, Promise<void>>();

export function resetSessionQueries(queryClient: QueryClient): Promise<void> {
  const existing = inFlightSessionResets.get(queryClient);
  if (existing) {
    return existing;
  }

  const run = (async () => {
    const nonAuthFilter = {
      predicate: (query: { queryKey: readonly unknown[] }) =>
        query.queryKey[0] !== queryKeys.authStatus[0],
    };
    await queryClient.cancelQueries(nonAuthFilter);
    queryClient.removeQueries(nonAuthFilter);
    queryClient.getMutationCache().clear();
    await queryClient.refetchQueries({ queryKey: queryKeys.authStatus });
    queryClient.removeQueries(nonAuthFilter);
  })().finally(() => {
    inFlightSessionResets.delete(queryClient);
  });

  inFlightSessionResets.set(queryClient, run);
  return run;
}

export function useAuth(): AuthStatus {
  const value = useContext(AuthContext);
  if (!value) {
    throw new Error('useAuth must be used inside AuthGate');
  }
  return value;
}

export function useSessionReset(): () => Promise<void> {
  const value = useContext(SessionResetContext);
  if (!value) {
    throw new Error('useSessionReset must be used inside AuthGate');
  }
  return value;
}

const MIN_PASSWORD_LENGTH = 10;
const OIDC_LOGIN_PATH = '/api/v1/auth/oidc/login';

export type RedirectHandler = (url: string) => void;

function defaultRedirect(url: string) {
  window.location.assign(url);
}

export function AuthGate({
  children,
  onRedirect = defaultRedirect,
}: {
  children: React.ReactNode;
  onRedirect?: RedirectHandler;
}) {
  const queryClient = useQueryClient();
  const statusQuery = useQuery({
    queryKey: queryKeys.authStatus,
    queryFn: ({ signal }) => getAuthStatus(signal),
    retry: false,
  });

  const resetSession = useCallback(() => resetSessionQueries(queryClient), [queryClient]);

  useEffect(() => {
    function handleUnauthorized() {
      void resetSession();
    }
    window.addEventListener('uniseerr:unauthorized', handleUnauthorized);
    return () => window.removeEventListener('uniseerr:unauthorized', handleUnauthorized);
  }, [resetSession]);

  if (statusQuery.isLoading) {
    return (
      <div className="flex min-h-screen items-center justify-center bg-[#0b0f19] text-slate-300">
        <Loader2 className="mr-2.5 h-5 w-5 animate-spin text-sky-400" />
        <span>Loading UniSeerr…</span>
      </div>
    );
  }

  if (statusQuery.isError) {
    return (
      <div className="flex min-h-screen items-center justify-center bg-[#0b0f19] p-4">
        <div className="w-full max-w-md rounded-2xl border border-rose-500/40 bg-[#141c2f] p-7 text-center shadow-2xl">
          <ShieldAlert className="mx-auto h-10 w-10 text-rose-400" />
          <h1 className="mt-4 text-xl font-semibold text-white">Unable to Reach UniSeerr</h1>
          <p className="mt-2 text-sm text-slate-400">
            {statusQuery.error instanceof Error
              ? statusQuery.error.message
              : 'Could not verify authentication status.'}
          </p>
          <button
            type="button"
            onClick={() => void statusQuery.refetch()}
            className="mt-6 inline-flex items-center gap-2 rounded-xl bg-sky-600 px-5 py-2.5 text-sm font-medium text-white transition hover:bg-sky-500"
          >
            <RefreshCw className="h-4 w-4" />
            Retry
          </button>
        </div>
      </div>
    );
  }

  const status = statusQuery.data;
  if (!status) {
    return null;
  }

  if (status.authenticated && status.user) {
    return (
      <AuthContext.Provider value={status}>
        <SessionResetContext.Provider value={resetSession}>{children}</SessionResetContext.Provider>
      </AuthContext.Provider>
    );
  }

  return (
    <AuthScreen
      status={status}
      onRedirect={onRedirect}
      onRetry={() => void statusQuery.refetch()}
      onAuthenticated={resetSession}
    />
  );
}

const KNOWN_AUTH_ERROR_MESSAGES: Readonly<Record<string, string>> = {
  access_denied: 'Sign-in was denied by the identity provider.',
  invalid_request: 'The sign-in request was invalid.',
  unauthorized_client: 'This client is not authorized with the identity provider.',
  server_error: 'The identity provider encountered an error.',
  temporarily_unavailable: 'The identity provider is temporarily unavailable.',
  oidc_failed: 'Single sign-on could not be completed. Please try again.',
  login_failed: 'Sign-in failed. Please try again.',
};

function AuthScreen({
  status,
  onRedirect,
  onRetry,
  onAuthenticated,
}: {
  status: AuthStatus;
  onRedirect: RedirectHandler;
  onRetry: () => void;
  onAuthenticated: () => Promise<void>;
}) {
  const location = useLocation();
  const [searchParams, setSearchParams] = useSearchParams();
  const [username, setUsername] = useState('');
  const [email, setEmail] = useState('');
  const [password, setPassword] = useState('');
  const [errorMessage, setErrorMessage] = useState<string | null>(null);
  const [submitting, setSubmitting] = useState(false);
  const autoRedirectedRef = useRef(false);

  const oidcLoginHref = `${OIDC_LOGIN_PATH}?redirect=${encodeURIComponent(`${location.pathname}${location.search}`)}`;
  const rawUrlAuthError = searchParams.get('error')?.trim().toLowerCase() ?? null;
  const mappedUrlAuthError =
    rawUrlAuthError && Object.prototype.hasOwnProperty.call(KNOWN_AUTH_ERROR_MESSAGES, rawUrlAuthError)
      ? KNOWN_AUTH_ERROR_MESSAGES[rawUrlAuthError]
      : null;
  const authError = errorMessage ?? mappedUrlAuthError;

  const isExternal = status.authMode === 'external';
  const isOidc = status.authMode === 'oidc';
  const isSetup =
    !status.initialized &&
    (status.authMode === 'local' || (isOidc && status.allowLocalFallback === true));
  const showLocalForm =
    !isExternal && (status.authMode === 'local' || isSetup || status.allowLocalFallback === true);
  const providerName = status.oidcProviderName?.trim();
  const ssoLabel = providerName ? `Sign in with ${providerName}` : 'Sign in with SSO';

  useEffect(() => {
    if (
      isOidc &&
      status.oidcAutoLogin === true &&
      !status.allowLocalFallback &&
      !authError &&
      !autoRedirectedRef.current
    ) {
      autoRedirectedRef.current = true;
      onRedirect(oidcLoginHref);
    }
  }, [isOidc, status.oidcAutoLogin, status.allowLocalFallback, authError, onRedirect, oidcLoginHref]);

  async function handleSubmit(event: React.FormEvent) {
    event.preventDefault();
    setErrorMessage(null);

    if (isSetup && password.length < MIN_PASSWORD_LENGTH) {
      setErrorMessage(`Password must be at least ${MIN_PASSWORD_LENGTH} characters long.`);
      return;
    }

    setSubmitting(true);
    try {
      if (isSetup) {
        await setupAdmin({
          username: username.trim(),
          email: email.trim() || undefined,
          password,
        });
      } else {
        await loginLocal({ username: username.trim(), password });
      }
      if (searchParams.has('error')) {
        const nextParams = new URLSearchParams(searchParams);
        nextParams.delete('error');
        setSearchParams(nextParams, { replace: true });
      }
      await onAuthenticated();
    } catch (error) {
      if (error instanceof ApiError) {
        setErrorMessage(error.message);
      } else {
        setErrorMessage('Authentication failed. Please try again.');
      }
    } finally {
      setSubmitting(false);
    }
  }

  return (
    <div className="flex min-h-screen items-center justify-center bg-[#0b0f19] p-4">
      <div className="w-full max-w-md rounded-2xl border border-slate-700/60 bg-[#141c2f] p-8 shadow-2xl">
        <div className="mb-6 flex flex-col items-center text-center">
          <div className="mb-3 flex h-12 w-12 items-center justify-center rounded-2xl bg-gradient-to-br from-sky-500 to-sky-600 text-white shadow-lg shadow-sky-950/50">
            <Sparkles className="h-6 w-6" aria-hidden="true" />
          </div>
          <h1 className="text-2xl font-bold tracking-tight text-white">UniSeerr</h1>
          <p className="mt-1 text-sm text-slate-400">
            {isExternal
              ? 'External Authentication Required'
              : isSetup
                ? 'Create the initial administrator account'
                : 'Sign in to discover and request media'}
          </p>
        </div>

        {isExternal ? (
          <div className="space-y-4">
            <div className="rounded-xl border border-amber-500/30 bg-amber-950/30 p-4 text-sm text-amber-100">
              <div className="flex items-start gap-2.5">
                <ShieldAlert className="mt-0.5 h-5 w-5 shrink-0 text-amber-300" />
                <div>
                  <p className="font-medium">Access must pass through your reverse proxy</p>
                  <p className="mt-1 text-amber-200/80">
                    No verified <code className="rounded bg-black/30 px-1 py-0.5">Remote-User</code>{' '}
                    header was received from a trusted proxy. Sign in through your identity provider
                    and retry.
                  </p>
                </div>
              </div>
            </div>
            <button
              type="button"
              onClick={onRetry}
              className="flex w-full items-center justify-center gap-2 rounded-xl bg-sky-600 px-4 py-2.5 text-sm font-semibold text-white transition hover:bg-sky-500"
            >
              <RefreshCw className="h-4 w-4" />
              Retry
            </button>
          </div>
        ) : (
          <div className="space-y-5">
            {isOidc ? (
              <a
                href={oidcLoginHref}
                className="flex w-full items-center justify-center gap-2 rounded-xl bg-sky-600 px-4 py-2.5 text-sm font-semibold text-white transition hover:bg-sky-500"
              >
                <KeyRound className="h-4 w-4" />
                {ssoLabel}
              </a>
            ) : null}

            {!showLocalForm && authError ? (
              <div
                role="alert"
                className="rounded-xl border border-rose-500/40 bg-rose-950/40 px-3.5 py-2.5 text-sm text-rose-200"
              >
                {authError}
              </div>
            ) : null}

            {isOidc && showLocalForm ? (
              <div className="flex items-center gap-3 text-xs uppercase tracking-wider text-slate-500">
                <span className="h-px flex-1 bg-slate-800" />
                <span>Or local account</span>
                <span className="h-px flex-1 bg-slate-800" />
              </div>
            ) : null}

            {showLocalForm ? (
              <form onSubmit={handleSubmit} className="space-y-4">
                <div>
                  <label htmlFor="auth-username" className="mb-1.5 block text-xs font-medium text-slate-300">
                    Username
                  </label>
                  <input
                    id="auth-username"
                    type="text"
                    required
                    autoComplete="username"
                    value={username}
                    onChange={(event) => setUsername(event.target.value)}
                    className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2.5 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
                    placeholder="admin"
                  />
                </div>

                {isSetup ? (
                  <div>
                    <label htmlFor="auth-email" className="mb-1.5 block text-xs font-medium text-slate-300">
                      Email (optional)
                    </label>
                    <input
                      id="auth-email"
                      type="email"
                      autoComplete="email"
                      value={email}
                      onChange={(event) => setEmail(event.target.value)}
                      className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2.5 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
                      placeholder="admin@example.com"
                    />
                  </div>
                ) : null}

                <div>
                  <label htmlFor="auth-password" className="mb-1.5 block text-xs font-medium text-slate-300">
                    Password
                  </label>
                  <input
                    id="auth-password"
                    type="password"
                    required
                    minLength={isSetup ? MIN_PASSWORD_LENGTH : undefined}
                    autoComplete={isSetup ? 'new-password' : 'current-password'}
                    value={password}
                    onChange={(event) => setPassword(event.target.value)}
                    className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2.5 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
                    placeholder={isSetup ? 'At least 10 characters' : 'Enter password'}
                  />
                  {isSetup ? (
                    <p className="mt-1 text-xs text-slate-400">
                      Minimum {MIN_PASSWORD_LENGTH} characters required.
                    </p>
                  ) : null}
                </div>

                {authError ? (
                  <div
                    role="alert"
                    className="rounded-xl border border-rose-500/40 bg-rose-950/40 px-3.5 py-2.5 text-sm text-rose-200"
                  >
                    {authError}
                  </div>
                ) : null}

                <button
                  type="submit"
                  disabled={submitting}
                  className="flex w-full items-center justify-center gap-2 rounded-xl bg-sky-600 px-4 py-2.5 text-sm font-semibold text-white transition hover:bg-sky-500 disabled:opacity-60"
                >
                  {submitting ? <Loader2 className="h-4 w-4 animate-spin" /> : <LogIn className="h-4 w-4" />}
                  {isSetup ? 'Create Admin Account' : 'Sign In'}
                </button>
              </form>
            ) : null}
          </div>
        )}
      </div>
    </div>
  );
}
