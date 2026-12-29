import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { Eye, EyeOff, Loader2, LogIn, LogOut, RotateCcw, Save, Trash2 } from 'lucide-react';
import { useEffect, useRef, useState, type FormEvent } from 'react';
import { ApiError } from '../../core/api/client';
import {
  getExtensionSettings,
  loginExtension,
  logoutExtension,
  REDACTED_SETTING_PLACEHOLDER,
  updateExtension,
  updateExtensionSettings,
} from '../../core/api/extensions';
import { invalidateExtensionQueries } from '../../core/api/invalidate';
import type { InstalledExtension, RedactedSettingField } from '../../core/api/types';
import { Badge } from '../../core/ui/Badge';
import { ModalDialog } from '../../core/ui/ModalDialog';
import { QueryErrorBanner } from '../../core/ui/QueryErrorBanner';
import { ToggleSwitch } from '../../core/ui/ToggleSwitch';
import { useToast } from '../../core/ui/ToastProvider';

type ProxyMode = 'default' | 'proxy' | 'direct';

function proxyModeFromValue(value: boolean | null | undefined): ProxyMode {
  if (value === true) {
    return 'proxy';
  }
  if (value === false) {
    return 'direct';
  }
  return 'default';
}

function proxyValueFromMode(mode: ProxyMode): boolean | null {
  if (mode === 'proxy') {
    return true;
  }
  if (mode === 'direct') {
    return false;
  }
  return null;
}

function buildInitialDraft(fields: RedactedSettingField[]): Record<string, string | boolean> {
  const draft: Record<string, string | boolean> = {};
  for (const field of fields) {
    if (field.secret) {
      draft[field.key] = '';
    } else if (field.type === 'boolean') {
      draft[field.key] =
        typeof field.value === 'boolean'
          ? field.value
          : typeof field.defaultValue === 'boolean'
            ? field.defaultValue
            : false;
    } else if (field.value !== undefined && field.value !== null) {
      draft[field.key] = String(field.value);
    } else if (field.defaultValue !== undefined && field.defaultValue !== null) {
      draft[field.key] = String(field.defaultValue);
    } else {
      draft[field.key] = '';
    }
  }
  return draft;
}

export function ExtensionSettingsModal({
  extension,
  onClose,
}: {
  extension: InstalledExtension | null;
  onClose: () => void;
}) {
  const queryClient = useQueryClient();
  const { pushToast } = useToast();

  const [draft, setDraft] = useState<Record<string, string | boolean>>({});
  const [proxyMode, setProxyMode] = useState<ProxyMode>('default');
  const [clearedSecrets, setClearedSecrets] = useState<Set<string>>(new Set());
  const [revealedSecrets, setRevealedSecrets] = useState<Set<string>>(new Set());
  const [formError, setFormError] = useState<string | null>(null);
  const [credentials, setCredentials] = useState<Record<string, string>>({});
  const [authError, setAuthError] = useState<string | null>(null);
  const [authChallenge, setAuthChallenge] = useState(false);
  const [signedInOverride, setSignedInOverride] = useState<boolean | null>(null);
  const [accountLabel, setAccountLabel] = useState<string | null>(null);

  const seededExtensionIdRef = useRef<string | null>(null);
  const draftDirtyRef = useRef(false);

  const settingsQuery = useQuery({
    queryKey: ['extension-settings', extension?.id],
    enabled: Boolean(extension),
    queryFn: () => getExtensionSettings(extension!.id),
  });

  const fields = settingsQuery.data?.fields ?? extension?.settings ?? [];
  const showProxySection = Boolean(
    extension &&
      (extension.proxyConfigured ||
        (extension.jpProxyPolicy && extension.jpProxyPolicy !== 'never')),
  );
  const showUnconfiguredProxyHint = Boolean(
    extension &&
      extension.jpProxyPolicy &&
      extension.jpProxyPolicy !== 'never' &&
      !extension.proxyConfigured,
  );
  const initialProxyMode = proxyModeFromValue(extension?.useProxy);
  const authLogin = extension?.authLogin;
  const sessionCookieField = authLogin
    ? fields.find((field) => field.key === authLogin.sessionCookieSettingKey)
    : undefined;
  const sessionCookieLabel = sessionCookieField?.label ?? 'Session Cookie';
  const effectiveSignedIn =
    signedInOverride !== null
      ? signedInOverride
      : sessionCookieField
        ? sessionCookieField.hasValue
        : Boolean(authLogin?.signedIn);

  useEffect(() => {
    if (!extension) {
      seededExtensionIdRef.current = null;
      draftDirtyRef.current = false;
      return;
    }
    if (settingsQuery.isError) {
      return;
    }
    const isNewExtension = seededExtensionIdRef.current !== extension.id;
    const hasFreshQueryFields = Boolean(settingsQuery.data?.fields);
    if (!isNewExtension && (!hasFreshQueryFields || draftDirtyRef.current)) {
      return;
    }
    setDraft(buildInitialDraft(settingsQuery.data?.fields ?? extension.settings));
    setClearedSecrets(new Set());
    setRevealedSecrets(new Set());
    setFormError(null);
    if (isNewExtension) {
      setProxyMode(proxyModeFromValue(extension.useProxy));
      setCredentials({});
      setAuthError(null);
      setAuthChallenge(false);
      setSignedInOverride(null);
      setAccountLabel(null);
    }
    seededExtensionIdRef.current = extension.id;
    if (isNewExtension || hasFreshQueryFields) {
      draftDirtyRef.current = false;
    }
  }, [extension?.id, settingsQuery.data?.fields, settingsQuery.isError]);

  const saveMutation = useMutation({
    mutationFn: async ({
      payload,
      nextUseProxy,
      shouldUpdateProxy,
    }: {
      payload: Record<string, unknown>;
      nextUseProxy: boolean | null;
      shouldUpdateProxy: boolean;
    }) => {
      if (fields.length > 0) {
        await updateExtensionSettings(extension!.id, payload);
      }
      if (shouldUpdateProxy) {
        await updateExtension(extension!.id, { useProxy: nextUseProxy });
      }
    },
    onSuccess: async () => {
      pushToast(`Saved settings for ${extension!.name}`, 'success');
      await Promise.all([
        invalidateExtensionQueries(queryClient),
        queryClient.invalidateQueries({ queryKey: ['extension-settings', extension!.id] }),
      ]);
      onClose();
    },
    onError: (error) => {
      setFormError(
        error instanceof ApiError ? error.message : 'Unable to save extension settings.',
      );
    },
  });

  const loginMutation = useMutation({
    mutationFn: (creds: Record<string, string>) => loginExtension(extension!.id, creds),
    onSuccess: async (result) => {
      if (!result.ok) {
        setAuthChallenge(Boolean(result.challenge));
        setAuthError(result.message ?? 'Sign-in failed.');
        return;
      }
      setAuthError(null);
      setAuthChallenge(false);
      setCredentials({});
      setSignedInOverride(true);
      setAccountLabel(result.accountLabel ?? null);
      pushToast(
        result.accountLabel
          ? `Signed in as ${result.accountLabel}`
          : `Signed in to ${extension!.name}`,
        'success',
      );
      await Promise.all([
        invalidateExtensionQueries(queryClient),
        queryClient.invalidateQueries({ queryKey: ['extension-settings', extension!.id] }),
      ]);
    },
    onError: (error) => {
      setAuthChallenge(false);
      setAuthError(error instanceof ApiError ? error.message : 'Unable to sign in.');
    },
  });

  const logoutMutation = useMutation({
    mutationFn: () => logoutExtension(extension!.id),
    onSuccess: async () => {
      setAuthError(null);
      setAuthChallenge(false);
      setCredentials({});
      setSignedInOverride(false);
      setAccountLabel(null);
      pushToast(`Signed out of ${extension!.name}`, 'success');
      await Promise.all([
        invalidateExtensionQueries(queryClient),
        queryClient.invalidateQueries({ queryKey: ['extension-settings', extension!.id] }),
      ]);
    },
    onError: (error) => {
      setAuthError(error instanceof ApiError ? error.message : 'Unable to sign out.');
    },
  });

  const isBusy =
    saveMutation.isPending || loginMutation.isPending || logoutMutation.isPending;

  if (!extension) {
    return null;
  }

  function handleToggleReveal(key: string) {
    setRevealedSecrets((current) => {
      const next = new Set(current);
      if (next.has(key)) {
        next.delete(key);
      } else {
        next.add(key);
      }
      return next;
    });
  }

  function handleToggleClearSecret(key: string) {
    draftDirtyRef.current = true;
    setClearedSecrets((current) => {
      const next = new Set(current);
      if (next.has(key)) {
        next.delete(key);
      } else {
        next.add(key);
        setDraft((prev) => ({ ...prev, [key]: '' }));
      }
      return next;
    });
  }

  function handleSubmit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    setFormError(null);
    const payload: Record<string, unknown> = {};

    for (const field of fields) {
      const rawValue = draft[field.key];
      if (field.secret) {
        if (clearedSecrets.has(field.key)) {
          payload[field.key] = null;
        } else if (typeof rawValue === 'string' && rawValue.length > 0) {
          payload[field.key] = rawValue;
        } else if (field.hasValue) {
          payload[field.key] = REDACTED_SETTING_PLACEHOLDER;
        }
        continue;
      }

      if (field.type === 'boolean') {
        payload[field.key] = Boolean(rawValue);
        continue;
      }

      if (field.type === 'number') {
        const text = typeof rawValue === 'string' ? rawValue.trim() : '';
        if (!text) {
          if (field.required) {
            setFormError(`${field.label} is required.`);
            return;
          }
          payload[field.key] = null;
          continue;
        }
        const parsed = Number(text);
        if (!Number.isFinite(parsed)) {
          setFormError(`${field.label} must be a valid number.`);
          return;
        }
        payload[field.key] = parsed;
        continue;
      }

      const text = typeof rawValue === 'string' ? rawValue.trim() : '';
      if (!text) {
        if (field.required) {
          setFormError(`${field.label} is required.`);
          return;
        }
        payload[field.key] = null;
      } else {
        payload[field.key] = text;
      }
    }

    const shouldUpdateProxy = showProxySection && proxyMode !== initialProxyMode;
    saveMutation.mutate({
      payload,
      nextUseProxy: proxyValueFromMode(proxyMode),
      shouldUpdateProxy,
    });
  }

  function handleSignIn() {
    if (!authLogin) {
      return;
    }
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
    <ModalDialog
      open={Boolean(extension)}
      title={`Settings — ${extension.name}`}
      subtitle="Leave stored secret fields blank to keep their current value."
      onClose={onClose}
      dismissible={!isBusy}
      maxWidthClass="max-w-lg"
    >
      <form onSubmit={handleSubmit} className="space-y-5">
        {formError ? (
          <div
            role="alert"
            className="rounded-xl border border-rose-500/40 bg-rose-950/40 px-3.5 py-2.5 text-xs text-rose-200"
          >
            {formError}
          </div>
        ) : null}

        {authLogin ? (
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
                  const authInputId = `ext-auth-${extension.id}-${field.key}`;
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
        ) : null}

        {showProxySection ? (
          <div className="space-y-1.5">
            <label
              htmlFor={`ext-proxy-${extension.id}`}
              className="text-xs font-medium text-slate-200"
            >
              VPN Proxy Routing
            </label>
            <select
              id={`ext-proxy-${extension.id}`}
              value={proxyMode}
              onChange={(event) => setProxyMode(event.target.value as ProxyMode)}
              className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2 text-sm text-white focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
            >
              <option value="default">Default (manifest)</option>
              <option value="proxy">Always via proxy</option>
              <option value="direct">Direct</option>
            </select>
            {showUnconfiguredProxyHint ? (
              <p className="rounded-lg border border-amber-500/40 bg-amber-950/30 px-3 py-2 text-xs text-amber-200">
                This extension recommends routing through a proxy, but <code>JP_PROXY_URL</code> is
                not configured on the server.
              </p>
            ) : null}
          </div>
        ) : null}

        {settingsQuery.isLoading ? (
          <div className="flex items-center justify-center gap-2 py-8 text-sm text-slate-400">
            <Loader2 className="h-4 w-4 animate-spin text-sky-400" aria-hidden="true" />
            Loading settings…
          </div>
        ) : settingsQuery.isError ? (
          <QueryErrorBanner
            error={settingsQuery.error}
            fallbackMessage="Failed to load extension settings."
            onRetry={() => void settingsQuery.refetch()}
          />
        ) : fields.length === 0 ? (
          <p className="rounded-xl border border-slate-800 bg-[#0b0f19] p-4 text-center text-sm text-slate-400">
            This extension has no configurable settings.
          </p>
        ) : (
          <div className="space-y-4">
            {fields.map((field) => {
              const inputId = `ext-setting-${extension.id}-${field.key}`;
              const isClearing = clearedSecrets.has(field.key);
              const isRevealed = revealedSecrets.has(field.key);
              const currentValue = draft[field.key];
              const canClearStoredSecret = field.secret && field.hasValue && !field.usesEnvFallback;

              if (field.type === 'boolean' && !field.secret) {
                return (
                  <div
                    key={field.key}
                    className="flex items-center justify-between gap-4 rounded-xl border border-slate-800 bg-[#0b0f19]/70 px-4 py-3"
                  >
                    <div className="min-w-0">
                      <label htmlFor={inputId} className="block text-sm font-medium text-slate-100">
                        {field.label}
                      </label>
                      {field.description ? (
                        <p className="mt-0.5 text-xs text-slate-400">{field.description}</p>
                      ) : null}
                    </div>
                    <ToggleSwitch
                      id={inputId}
                      checked={Boolean(currentValue)}
                      onChange={(next) => {
                        draftDirtyRef.current = true;
                        setDraft((prev) => ({ ...prev, [field.key]: next }));
                      }}
                      label={field.label}
                    />
                  </div>
                );
              }

              return (
                <div key={field.key} className="space-y-1.5">
                  <div className="flex flex-wrap items-center justify-between gap-2">
                    <label htmlFor={inputId} className="text-xs font-medium text-slate-200">
                      {field.label}
                      {field.required ? <span className="ml-1 text-amber-300">*</span> : null}
                    </label>
                    <div className="flex items-center gap-1.5">
                      {field.secret && field.usesEnvFallback ? (
                        <Badge tone="sky">Using server env key</Badge>
                      ) : field.secret && field.hasValue && !isClearing ? (
                        <Badge tone="emerald">Configured</Badge>
                      ) : isClearing ? (
                        <Badge tone="rose">Will clear</Badge>
                      ) : null}
                    </div>
                  </div>

                  {field.type === 'select' && !field.secret ? (
                    <select
                      id={inputId}
                      value={typeof currentValue === 'string' ? currentValue : ''}
                      onChange={(event) => {
                        draftDirtyRef.current = true;
                        setDraft((prev) => ({ ...prev, [field.key]: event.target.value }));
                      }}
                      className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2 text-sm text-white focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
                    >
                      {!field.required ? <option value="">Default</option> : null}
                      {(field.options ?? []).map((option) => (
                        <option key={option} value={option}>
                          {option}
                        </option>
                      ))}
                    </select>
                  ) : field.secret ? (
                    <div className="flex items-center gap-2">
                      <div className="relative flex-1">
                        <input
                          id={inputId}
                          type={isRevealed ? 'text' : 'password'}
                          disabled={isClearing}
                          autoComplete="off"
                          value={typeof currentValue === 'string' ? currentValue : ''}
                          onChange={(event) => {
                            draftDirtyRef.current = true;
                            setDraft((prev) => ({ ...prev, [field.key]: event.target.value }));
                          }}
                          placeholder={
                            isClearing
                              ? 'Will be cleared on save'
                              : field.usesEnvFallback
                                ? 'Using server env key (enter to override)'
                                : field.hasValue
                                  ? 'Configured (leave blank to keep)'
                                  : `Enter ${field.label}`
                          }
                          className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] py-2 pr-10 pl-3.5 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30 disabled:opacity-50"
                        />
                        <button
                          type="button"
                          onClick={() => handleToggleReveal(field.key)}
                          aria-label={isRevealed ? `Hide ${field.label}` : `Show ${field.label}`}
                          className="absolute top-1/2 right-2.5 -translate-y-1/2 rounded p-1 text-slate-400 hover:text-white"
                        >
                          {isRevealed ? (
                            <EyeOff className="h-4 w-4" aria-hidden="true" />
                          ) : (
                            <Eye className="h-4 w-4" aria-hidden="true" />
                          )}
                        </button>
                      </div>
                      {canClearStoredSecret ? (
                        <button
                          type="button"
                          onClick={() => handleToggleClearSecret(field.key)}
                          aria-label={isClearing ? `Undo clearing ${field.label}` : `Clear ${field.label}`}
                          className="inline-flex h-[38px] shrink-0 items-center gap-1 rounded-xl border border-slate-700 bg-slate-900/70 px-3 text-xs font-medium text-slate-300 transition hover:border-slate-600 hover:text-white"
                        >
                          {isClearing ? (
                            <>
                              <RotateCcw className="h-3.5 w-3.5" aria-hidden="true" />
                              Undo
                            </>
                          ) : (
                            <>
                              <Trash2 className="h-3.5 w-3.5" aria-hidden="true" />
                              Clear
                            </>
                          )}
                        </button>
                      ) : null}
                    </div>
                  ) : (
                    <input
                      id={inputId}
                      type={field.type === 'number' ? 'number' : 'text'}
                      value={typeof currentValue === 'string' ? currentValue : ''}
                      onChange={(event) => {
                        draftDirtyRef.current = true;
                        setDraft((prev) => ({ ...prev, [field.key]: event.target.value }));
                      }}
                      placeholder={
                        field.defaultValue !== undefined && field.defaultValue !== null
                          ? String(field.defaultValue)
                          : `Enter ${field.label}`
                      }
                      className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
                    />
                  )}

                  {field.description ? (
                    <p className="text-xs text-slate-400">{field.description}</p>
                  ) : null}
                </div>
              );
            })}
          </div>
        )}

        <div className="flex justify-end gap-2.5 border-t border-slate-800 pt-4">
          <button
            type="button"
            disabled={isBusy}
            onClick={onClose}
            className="rounded-xl border border-slate-700 px-4 py-2 text-sm font-medium text-slate-300 transition hover:bg-slate-800 hover:text-white disabled:opacity-50"
          >
            Cancel
          </button>
          <button
            type="submit"
            disabled={
              isBusy ||
              settingsQuery.isLoading ||
              settingsQuery.isError ||
              (fields.length === 0 && !showProxySection)
            }
            className="inline-flex items-center gap-1.5 rounded-xl bg-sky-600 px-4 py-2 text-sm font-semibold text-white transition hover:bg-sky-500 disabled:opacity-50"
          >
            {saveMutation.isPending ? (
              <Loader2 className="h-4 w-4 animate-spin" aria-hidden="true" />
            ) : (
              <Save className="h-4 w-4" aria-hidden="true" />
            )}
            Save Settings
          </button>
        </div>
      </form>
    </ModalDialog>
  );
}
