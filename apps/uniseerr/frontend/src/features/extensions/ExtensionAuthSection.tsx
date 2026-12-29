import { useMutation, useQueryClient } from '@tanstack/react-query';
import { useToast } from '@uniseerr/arr-ui/primitives';
import { Loader2, LogIn, LogOut } from 'lucide-react';
import { useState } from 'react';
import { ApiError } from '../../core/api/client';
import { loginExtension, logoutExtension } from '../../core/api/extensions';
import { invalidateExtensionMutation } from '../../core/api/invalidate';
import type { ExtensionAuthLoginInfo } from '../../core/api/types';
import { Badge } from '../../core/ui/Badge';

export function ExtensionAuthSection({
  extensionId,
  extensionName,
  authLogin,
  sessionCookieLabel,
  effectiveSignedIn,
  disabled,
  onSignedIn,
  onSignedOut,
}: {
  extensionId: string;
  extensionName: string;
  authLogin: ExtensionAuthLoginInfo;
  sessionCookieLabel: string;
  effectiveSignedIn: boolean;
  disabled: boolean;
  onSignedIn: (cookieSettingKey: string) => void;
  onSignedOut: () => void;
}) {
  const queryClient = useQueryClient();
  const { pushToast } = useToast();

  const [credentials, setCredentials] = useState<Record<string, string>>({});
  const [authError, setAuthError] = useState<string | null>(null);
  const [authChallenge, setAuthChallenge] = useState(false);
  const [accountLabel, setAccountLabel] = useState<string | null>(null);

  const loginMutation = useMutation({
    mutationFn: (creds: Record<string, string>) => loginExtension(extensionId, creds),
    onSuccess: async (result) => {
      if (!result.ok) {
        setAuthChallenge(Boolean(result.challenge));
        setAuthError(result.message ?? 'Sign-in failed.');
        return;
      }
      setAuthError(null);
      setAuthChallenge(false);
      setCredentials({});
      setAccountLabel(result.accountLabel ?? null);
      onSignedIn(authLogin.sessionCookieSettingKey);
      pushToast(
        result.accountLabel
          ? `Signed in as ${result.accountLabel}`
          : `Signed in to ${extensionName}`,
        'success',
      );
      await invalidateExtensionMutation(queryClient, extensionId);
    },
    onError: (error) => {
      setAuthChallenge(false);
      setAuthError(error instanceof ApiError ? error.message : 'Unable to sign in.');
    },
  });

  const logoutMutation = useMutation({
    mutationFn: () => logoutExtension(extensionId),
    onSuccess: async () => {
      setAuthError(null);
      setAuthChallenge(false);
      setCredentials({});
      setAccountLabel(null);
      onSignedOut();
      pushToast(`Signed out of ${extensionName}`, 'success');
      await invalidateExtensionMutation(queryClient, extensionId);
    },
    onError: (error) => {
      setAuthError(error instanceof ApiError ? error.message : 'Unable to sign out.');
    },
  });

  const isBusy = disabled || loginMutation.isPending || logoutMutation.isPending;

  function handleSignIn() {
    setAuthError(null);
    setAuthChallenge(false);
    const payload: Record<string, string> = {};
    for (const field of authLogin.fields) {
      const rawValue = credentials[field.key] ?? '';
      const isBlank = field.type === 'secret' ? rawValue.length === 0 : rawValue.trim().length === 0;
      if (field.required && isBlank) {
        setAuthError(`${field.label} is required.`);
        return;
      }
      if (rawValue.length > 0) {
        payload[field.key] = rawValue;
      }
    }
    loginMutation.mutate(payload);
  }

  return (
    <section className="space-y-3 rounded-xl border border-slate-800 bg-[#0b0f19]/70 p-4">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <div className="min-w-0">
          <h3 className="text-sm font-semibold text-slate-100">{authLogin.label}</h3>
          {authLogin.description ? (
            <p className="mt-0.5 text-xs text-slate-400">{authLogin.description}</p>
          ) : null}
        </div>
        {effectiveSignedIn ? <Badge tone="emerald">Signed in</Badge> : null}
      </div>

      {authError ? (
        <div
          role="alert"
          className="rounded-xl border border-rose-500/40 bg-rose-950/40 px-3.5 py-2.5 text-xs text-rose-200"
        >
          <p>{authError}</p>
          {authChallenge ? (
            <p className="mt-1 text-amber-200">
              Sign in using your browser and paste the cookie into the{' '}
              <strong>{sessionCookieLabel}</strong> field below.
            </p>
          ) : null}
        </div>
      ) : null}

      {effectiveSignedIn ? (
        <div className="flex flex-wrap items-center justify-between gap-3">
          <p className="text-xs text-slate-400">
            {accountLabel ? `Active session for ${accountLabel}.` : 'Session cookie is stored.'}
          </p>
          <button
            type="button"
            disabled={isBusy}
            onClick={() => logoutMutation.mutate()}
            className="inline-flex items-center gap-1.5 rounded-xl border border-slate-700 bg-slate-900/80 px-3.5 py-2 text-xs font-medium text-slate-200 transition hover:border-slate-600 hover:text-white disabled:opacity-50"
          >
            {logoutMutation.isPending ? (
              <Loader2 className="h-3.5 w-3.5 animate-spin" aria-hidden="true" />
            ) : (
              <LogOut className="h-3.5 w-3.5" aria-hidden="true" />
            )}
            Sign Out
          </button>
        </div>
      ) : (
        <div className="space-y-3">
          {authLogin.fields.map((field) => {
            const authInputId = `ext-auth-${extensionId}-${field.key}`;
            return (
              <div key={field.key} className="space-y-1">
                <label htmlFor={authInputId} className="text-xs font-medium text-slate-200">
                  {field.label}
                  {field.required ? <span className="ml-1 text-amber-300">*</span> : null}
                </label>
                <input
                  id={authInputId}
                  type={field.type === 'secret' ? 'password' : 'text'}
                  autoComplete="off"
                  value={credentials[field.key] ?? ''}
                  onChange={(event) =>
                    setCredentials((prev) => ({ ...prev, [field.key]: event.target.value }))
                  }
                  placeholder={`Enter ${field.label}`}
                  className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
                />
              </div>
            );
          })}
          <div className="flex justify-end">
            <button
              type="button"
              disabled={isBusy}
              onClick={handleSignIn}
              className="inline-flex items-center gap-1.5 rounded-xl bg-sky-600 px-3.5 py-2 text-xs font-semibold text-white transition hover:bg-sky-500 disabled:opacity-50"
            >
              {loginMutation.isPending ? (
                <Loader2 className="h-3.5 w-3.5 animate-spin" aria-hidden="true" />
              ) : (
                <LogIn className="h-3.5 w-3.5" aria-hidden="true" />
              )}
              Sign In
            </button>
          </div>
        </div>
      )}
    </section>
  );
}
