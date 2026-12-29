import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { formatActionError, Modal, useToast } from '@uniseerr/arr-ui/primitives';
import { Loader2, Save } from 'lucide-react';
import { useState, type FormEvent } from 'react';
import {
  getExtensionSettings,
  REDACTED_SETTING_PLACEHOLDER,
  updateExtension,
  updateExtensionSettings,
} from '../../core/api/extensions';
import { invalidateExtensionMutation } from '../../core/api/invalidate';
import { queryKeys } from '../../core/api/queryKeys';
import type { InstalledExtension } from '../../core/api/types';
import { QueryErrorBanner } from '../../core/ui/QueryErrorBanner';
import { ExtensionAuthSection } from './ExtensionAuthSection';
import {
  ExtensionProxySection,
  proxyModeFromValue,
  proxyValueFromMode,
  type ProxyMode,
} from './ExtensionProxySection';
import {
  ExtensionSchemaFieldList,
  initialFieldValue,
} from './ExtensionSchemaFieldList';

export function ExtensionSettingsModal({
  extension,
  onClose,
}: {
  extension: InstalledExtension | null;
  onClose: () => void;
}) {
  const queryClient = useQueryClient();
  const { pushToast } = useToast();

  const [draftOverrides, setDraftOverrides] = useState<Record<string, string | boolean>>({});
  const [proxyModeOverride, setProxyModeOverride] = useState<ProxyMode | null>(null);
  const [clearedSecrets, setClearedSecrets] = useState<Set<string>>(() => new Set());
  const [revealedSecrets, setRevealedSecrets] = useState<Set<string>>(() => new Set());
  const [formError, setFormError] = useState<string | null>(null);
  const [signedInOverride, setSignedInOverride] = useState<boolean | null>(null);

  const settingsQuery = useQuery({
    queryKey: queryKeys.extensionSettings(extension?.id ?? ''),
    enabled: Boolean(extension),
    queryFn: ({ signal }) => getExtensionSettings(extension!.id, signal),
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
  const proxyMode = proxyModeOverride ?? initialProxyMode;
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

  const saveMutation = useMutation({
    mutationFn: async ({
      extensionId,
      payload,
      nextUseProxy,
      shouldUpdateProxy,
    }: {
      extensionId: string;
      payload: Record<string, unknown>;
      nextUseProxy: boolean | null;
      shouldUpdateProxy: boolean;
    }) => {
      let settingsSaved = false;
      if (fields.length > 0) {
        await updateExtensionSettings(extensionId, payload);
        settingsSaved = true;
      }
      if (shouldUpdateProxy) {
        try {
          await updateExtension(extensionId, { useProxy: nextUseProxy });
        } catch (error) {
          if (settingsSaved) {
            await invalidateExtensionMutation(queryClient, extensionId);
          }
          throw error;
        }
      }
    },
    onSuccess: async (_data, variables) => {
      pushToast(`Saved settings for ${extension!.name}`, 'success');
      await invalidateExtensionMutation(queryClient, variables.extensionId);
      onClose();
    },
    onError: (error) => {
      setFormError(formatActionError(error, 'Unable to save extension settings.'));
    },
  });

  if (!extension) {
    return null;
  }

  function handleFieldChange(key: string, value: string | boolean) {
    setDraftOverrides((prev) => ({ ...prev, [key]: value }));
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
    setClearedSecrets((current) => {
      const next = new Set(current);
      if (next.has(key)) {
        next.delete(key);
      } else {
        next.add(key);
        setDraftOverrides((prev) => ({ ...prev, [key]: '' }));
      }
      return next;
    });
  }

  function handleSubmit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    setFormError(null);
    const payload: Record<string, unknown> = {};

    for (const field of fields) {
      const rawValue =
        field.key in draftOverrides ? draftOverrides[field.key] : initialFieldValue(field);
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
      extensionId: extension!.id,
      payload,
      nextUseProxy: proxyValueFromMode(proxyMode),
      shouldUpdateProxy,
    });
  }

  return (
    <Modal
      open
      title={`Settings — ${extension.name}`}
      subtitle="Leave stored secret fields blank to keep their current value."
      onClose={onClose}
      dismissible={!saveMutation.isPending}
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
          <ExtensionAuthSection
            extensionId={extension.id}
            extensionName={extension.name}
            authLogin={authLogin}
            sessionCookieLabel={sessionCookieLabel}
            effectiveSignedIn={effectiveSignedIn}
            disabled={saveMutation.isPending}
            onSignedIn={(cookieKey) => {
              setSignedInOverride(true);
              if (cookieKey) {
                setClearedSecrets((current) => {
                  if (!current.has(cookieKey)) {
                    return current;
                  }
                  const next = new Set(current);
                  next.delete(cookieKey);
                  return next;
                });
                setDraftOverrides((current) => {
                  if (!(cookieKey in current)) {
                    return current;
                  }
                  const next = { ...current };
                  delete next[cookieKey];
                  return next;
                });
              }
            }}
            onSignedOut={() => setSignedInOverride(false)}
          />
        ) : null}

        {showProxySection ? (
          <ExtensionProxySection
            extensionId={extension.id}
            proxyMode={proxyMode}
            showUnconfiguredHint={showUnconfiguredProxyHint}
            onChange={setProxyModeOverride}
          />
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
        ) : (
          <ExtensionSchemaFieldList
            extensionId={extension.id}
            fields={fields}
            draftOverrides={draftOverrides}
            clearedSecrets={clearedSecrets}
            revealedSecrets={revealedSecrets}
            onFieldChange={handleFieldChange}
            onToggleReveal={handleToggleReveal}
            onToggleClearSecret={handleToggleClearSecret}
          />
        )}

        <div className="flex justify-end gap-2.5 border-t border-slate-800 pt-4">
          <button
            type="button"
            disabled={saveMutation.isPending}
            onClick={onClose}
            className="rounded-xl border border-slate-700 px-4 py-2 text-sm font-medium text-slate-300 transition hover:bg-slate-800 hover:text-white disabled:opacity-50"
          >
            Cancel
          </button>
          <button
            type="submit"
            disabled={
              saveMutation.isPending ||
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
    </Modal>
  );
}
