import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { AlertTriangle, CheckCircle2, Loader2, Pencil, PlugZap, Plus, Trash2, XCircle } from 'lucide-react';
import { useRef, useState } from 'react';
import { apiFetch, ApiError } from '../../core/api/client';
import {
  SERVICE_INSTANCE_KINDS,
  type InstanceTestResult,
  type ServiceInstance,
  type ServiceInstanceInput,
  type ServiceInstanceKind,
  type ServiceInstanceUpdateInput,
} from '../../core/api/types';
import { Badge } from '../../core/ui/Badge';
import { useToast } from '../../core/ui/ToastProvider';

function extractOrigin(rawUrl: string): string | null {
  try {
    return new URL(rawUrl).origin;
  } catch {
    return null;
  }
}

function testMessage(instance: ServiceInstance, ok: boolean, message: string) {
  if (!ok || instance.kind !== 'scryer') return message;
  return instance.apiKeySet
    ? 'Scryer health check passed. API key not verified.'
    : 'Scryer health check passed. API key missing.';
}

export function InstancesSection() {
  const queryClient = useQueryClient();
  const { pushToast } = useToast();

  const [editing, setEditing] = useState<ServiceInstance | null>(null);
  const [name, setName] = useState('');
  const [kind, setKind] = useState<ServiceInstanceKind>('radarr');
  const [baseUrl, setBaseUrl] = useState('');
  const [publicUrl, setPublicUrl] = useState('');
  const [apiKey, setApiKey] = useState('');
  const apiKeyInput = useRef<HTMLInputElement>(null);
  const [webhookSecret, setWebhookSecret] = useState('');
  const [clearApiKey, setClearApiKey] = useState(false);
  const [clearWebhookSecret, setClearWebhookSecret] = useState(false);
  const [enabled, setEnabled] = useState(true);
  const [isDefault, setIsDefault] = useState(false);
  const [isAdult, setIsAdult] = useState(false);

  const instancesQuery = useQuery({
    queryKey: ['admin-instances'],
    queryFn: () => apiFetch<{ items: ServiceInstance[] }>('/api/v1/instances'),
  });

  const resetForm = () => {
    setEditing(null);
    setName('');
    setKind('radarr');
    setBaseUrl('');
    setPublicUrl('');
    setApiKey('');
    setWebhookSecret('');
    setClearApiKey(false);
    setClearWebhookSecret(false);
    setEnabled(true);
    setIsDefault(false);
    setIsAdult(false);
  };

  const loadForEdit = (instance: ServiceInstance) => {
    setEditing(instance);
    setName(instance.name);
    setKind(instance.kind);
    setBaseUrl(instance.baseUrl);
    setPublicUrl(instance.publicUrl ?? '');
    setApiKey('');
    setWebhookSecret('');
    setClearApiKey(false);
    setClearWebhookSecret(false);
    setEnabled(instance.enabled);
    setIsDefault(instance.isDefault);
    setIsAdult(instance.isAdult ?? false);
  };

  const originChanged = Boolean(
    editing &&
      extractOrigin(editing.baseUrl) !== null &&
      extractOrigin(baseUrl) !== null &&
      extractOrigin(editing.baseUrl) !== extractOrigin(baseUrl),
  );

  const saveMutation = useMutation({
    mutationFn: () => {
      const trimmedPublicUrl = publicUrl.trim();
      if (editing) {
        const payload: ServiceInstanceUpdateInput = {
          name: name.trim(),
          baseUrl: baseUrl.trim(),
          enabled,
          isDefault,
          isAdult,
        };
        if (trimmedPublicUrl.length > 0) {
          payload.publicUrl = trimmedPublicUrl;
        } else if (editing.publicUrl) {
          payload.clearPublicUrl = true;
        }
        if (clearApiKey) {
          payload.clearApiKey = true;
        } else if (apiKey.trim().length > 0) {
          payload.apiKey = apiKey.trim();
        }
        if (clearWebhookSecret) {
          payload.clearWebhookSecret = true;
        } else if (webhookSecret.trim().length > 0) {
          payload.webhookSecret = webhookSecret.trim();
        }
        return apiFetch<ServiceInstance>(`/api/v1/instances/${encodeURIComponent(editing.id)}`, {
          method: 'PATCH',
          body: JSON.stringify(payload),
        });
      }

      const payload: ServiceInstanceInput = {
        name: name.trim(),
        kind,
        baseUrl: baseUrl.trim(),
        enabled,
        isDefault,
        isAdult,
      };
      if (trimmedPublicUrl.length > 0) {
        payload.publicUrl = trimmedPublicUrl;
      }
      if (apiKey.trim().length > 0) {
        payload.apiKey = apiKey.trim();
      }
      if (webhookSecret.trim().length > 0) {
        payload.webhookSecret = webhookSecret.trim();
      }
      return apiFetch<ServiceInstance>('/api/v1/instances', {
        method: 'POST',
        body: JSON.stringify(payload),
      });
    },
    onSuccess: async () => {
      pushToast(editing ? 'Instance updated' : 'Instance added', 'success');
      resetForm();
      await Promise.all([
        queryClient.invalidateQueries({ queryKey: ['admin-instances'] }),
        queryClient.invalidateQueries({ queryKey: ['discover'] }),
        queryClient.invalidateQueries({ queryKey: ['library'] }),
        queryClient.invalidateQueries({ queryKey: ['requests'] }),
      ]);
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Unable to save instance', 'error');
    },
  });

  const testMutation = useMutation({
    mutationFn: ({ id }: ServiceInstance) =>
      apiFetch<InstanceTestResult>(`/api/v1/instances/${encodeURIComponent(id)}/test`, {
        method: 'POST',
      }),
    onSuccess: async (result, instance) => {
      const tone = instance.kind === 'scryer' ? 'info' : 'success';
      pushToast(testMessage(instance, result.ok, result.message), result.ok ? tone : 'error');
      await queryClient.invalidateQueries({ queryKey: ['admin-instances'] });
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Connection test failed', 'error');
    },
  });

  const deleteMutation = useMutation({
    mutationFn: (id: string) =>
      apiFetch(`/api/v1/instances/${encodeURIComponent(id)}`, { method: 'DELETE' }),
    onSuccess: async (_data, deletedId) => {
      if (editing?.id === deletedId) {
        resetForm();
      }
      pushToast('Instance removed', 'success');
      await Promise.all([
        queryClient.invalidateQueries({ queryKey: ['admin-instances'] }),
        queryClient.invalidateQueries({ queryKey: ['discover'] }),
        queryClient.invalidateQueries({ queryKey: ['library'] }),
        queryClient.invalidateQueries({ queryKey: ['requests'] }),
      ]);
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Unable to remove instance', 'error');
    },
  });

  const instances = instancesQuery.data?.items ?? [];

  return (
    <div className="space-y-6">
      <form
        onSubmit={(event) => {
          event.preventDefault();
          saveMutation.mutate();
        }}
        className="space-y-4 rounded-2xl border border-slate-800/90 bg-[#141c2f] p-5"
      >
        <div className="flex items-center justify-between">
          <h2 className="text-base font-semibold text-white">
            {editing ? `Edit Instance: ${editing.name}` : 'Add Service Instance'}
          </h2>
          {editing ? (
            <button
              type="button"
              onClick={resetForm}
              className="text-xs font-medium text-slate-400 hover:text-white"
            >
              Cancel Edit
            </button>
          ) : null}
        </div>

        <div className="grid gap-4 md:grid-cols-2">
          <div>
            <label htmlFor="instance-name" className="mb-1 block text-xs font-medium text-slate-300">
              Display Name
            </label>
            <input
              id="instance-name"
              required
              value={name}
              onChange={(event) => setName(event.target.value)}
              placeholder="Primary Inkarr"
              className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white focus:border-indigo-500 focus:outline-none"
            />
          </div>

          <div>
            <label htmlFor="instance-kind" className="mb-1 block text-xs font-medium text-slate-300">
              Service Type
            </label>
            <select
              id="instance-kind"
              value={kind}
              disabled={Boolean(editing)}
              onChange={(event) => setKind(event.target.value as ServiceInstanceKind)}
              className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white focus:border-indigo-500 focus:outline-none disabled:opacity-60"
            >
              {SERVICE_INSTANCE_KINDS.map((option) => (
                <option key={option.value} value={option.value}>
                  {option.label} ({option.group})
                </option>
              ))}
            </select>
          </div>

          <div className="md:col-span-2">
            <label htmlFor="instance-url" className="mb-1 block text-xs font-medium text-slate-300">
              Base URL
            </label>
            <input
              id="instance-url"
              type="url"
              required
              value={baseUrl}
              onChange={(event) => setBaseUrl(event.target.value)}
              placeholder="http://inkarr:8080"
              className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white focus:border-indigo-500 focus:outline-none"
            />
          </div>

          <div className="md:col-span-2">
            <label htmlFor="instance-public-url" className="mb-1 block text-xs font-medium text-slate-300">
              Public URL (optional)
            </label>
            <input
              id="instance-public-url"
              type="url"
              value={publicUrl}
              onChange={(event) => setPublicUrl(event.target.value)}
              placeholder="https://inkarr.example.com"
              className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white placeholder-slate-500 focus:border-indigo-500 focus:outline-none"
            />
          </div>

          {originChanged ? (
            <div
              role="alert"
              className="space-y-2.5 rounded-xl border border-amber-500/40 bg-amber-950/30 p-3 text-xs text-amber-100 md:col-span-2"
            >
              <div className="flex items-start gap-2.5">
                <AlertTriangle className="mt-0.5 h-4 w-4 shrink-0 text-amber-300" />
                <span>
                  Origin change detected: changing the server host or port clears stored trust.
                  Please re-enter or explicitly clear the API key and webhook secret to prevent
                  sending credentials to a new origin.
                </span>
              </div>
              {editing?.apiKeySet || editing?.webhookSecretSet ? (
                <div className="flex flex-wrap gap-4 pl-6 text-amber-50">
                  {editing.apiKeySet ? (
                    <label className="flex items-center gap-2">
                      <input
                        type="checkbox"
                        checked={clearApiKey}
                        onChange={(event) => {
                          const checked = event.target.checked;
                          setClearApiKey(checked);
                          if (checked) {
                            setApiKey('');
                          }
                        }}
                        className="h-4 w-4 accent-amber-500"
                      />
                      Clear stored API key
                    </label>
                  ) : null}
                  {editing.webhookSecretSet ? (
                    <label className="flex items-center gap-2">
                      <input
                        type="checkbox"
                        checked={clearWebhookSecret}
                        onChange={(event) => {
                          const checked = event.target.checked;
                          setClearWebhookSecret(checked);
                          if (checked) {
                            setWebhookSecret('');
                          }
                        }}
                        className="h-4 w-4 accent-amber-500"
                      />
                      Clear stored webhook secret
                    </label>
                  ) : null}
                </div>
              ) : null}
            </div>
          ) : null}

          <div>
            <label htmlFor="instance-apikey" className="mb-1 block text-xs font-medium text-slate-300">
              API Key (write-only)
            </label>
            <input
              id="instance-apikey"
              ref={apiKeyInput}
              aria-describedby={kind === 'scryer' ? 'scryer-key-help' : undefined}
              type="password"
              autoComplete="off"
              disabled={clearApiKey}
              value={apiKey}
              onChange={(event) => setApiKey(event.target.value)}
              placeholder={
                clearApiKey
                  ? 'Will be cleared on save'
                  : editing?.apiKeySet && !originChanged
                    ? 'Stored — leave blank to keep'
                    : 'Enter API key'
              }
              className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white placeholder-slate-500 focus:border-indigo-500 focus:outline-none disabled:opacity-60"
            />
            {editing?.apiKeySet && !originChanged ? (
              <label className="mt-1.5 flex items-center gap-2 text-xs text-slate-300">
                <input
                  type="checkbox"
                  checked={clearApiKey}
                  onChange={(event) => {
                    const checked = event.target.checked;
                    setClearApiKey(checked);
                    if (checked) {
                      setApiKey('');
                    }
                  }}
                  className="h-3.5 w-3.5 accent-amber-500"
                />
                Clear stored API key
              </label>
            ) : null}
            {kind === 'scryer' && (
              <p id="scryer-key-help" className="mt-1 text-xs text-slate-300">
                Scryer requires an API key for library sync and requests. Test Connection only checks server health.
              </p>
            )}
          </div>

          <div>
            <label htmlFor="instance-webhook-secret" className="mb-1 block text-xs font-medium text-slate-300">
              Webhook Secret (write-only)
            </label>
            <input
              id="instance-webhook-secret"
              type="password"
              autoComplete="off"
              disabled={clearWebhookSecret}
              value={webhookSecret}
              onChange={(event) => setWebhookSecret(event.target.value)}
              placeholder={
                clearWebhookSecret
                  ? 'Will be cleared on save'
                  : editing?.webhookSecretSet
                    ? 'Stored — leave blank to keep'
                    : 'Optional HMAC secret'
              }
              className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white placeholder-slate-500 focus:border-indigo-500 focus:outline-none disabled:opacity-60"
            />
            {editing?.webhookSecretSet && !originChanged ? (
              <label className="mt-1.5 flex items-center gap-2 text-xs text-slate-300">
                <input
                  type="checkbox"
                  checked={clearWebhookSecret}
                  onChange={(event) => {
                    const checked = event.target.checked;
                    setClearWebhookSecret(checked);
                    if (checked) {
                      setWebhookSecret('');
                    }
                  }}
                  className="h-3.5 w-3.5 accent-amber-500"
                />
                Clear stored webhook secret
              </label>
            ) : null}
          </div>
        </div>

        <div className="flex flex-wrap items-center justify-between gap-4 pt-1">
          <div className="flex flex-wrap items-center gap-4 text-sm text-slate-300">
            <label className="flex items-center gap-2">
              <input
                type="checkbox"
                checked={enabled}
                onChange={(event) => setEnabled(event.target.checked)}
                className="h-4 w-4 accent-indigo-500"
              />
              Enabled
            </label>
            <label className="flex items-center gap-2">
              <input
                type="checkbox"
                checked={isDefault}
                onChange={(event) => setIsDefault(event.target.checked)}
                className="h-4 w-4 accent-indigo-500"
              />
              Default for type
            </label>
            <label className="flex items-center gap-2">
              <input
                type="checkbox"
                checked={isAdult}
                onChange={(event) => setIsAdult(event.target.checked)}
                className="h-4 w-4 accent-rose-500"
              />
              18+ / Adult instance
            </label>
          </div>

          <button
            type="submit"
            disabled={saveMutation.isPending}
            className="inline-flex items-center gap-1.5 rounded-xl bg-indigo-600 px-4 py-2 text-sm font-semibold text-white hover:bg-indigo-500 disabled:opacity-60"
          >
            {saveMutation.isPending ? <Loader2 className="h-4 w-4 animate-spin" /> : <Plus className="h-4 w-4" />}
            {editing ? 'Save Changes' : 'Add Instance'}
          </button>
        </div>
      </form>

      <div className="space-y-3">
        {instances.map((instance) => (
          <div
            key={instance.id}
            className="flex flex-col gap-3 rounded-2xl border border-slate-800/90 bg-[#141c2f] p-4 sm:flex-row sm:items-center sm:justify-between"
          >
            <div className="space-y-1">
              <div className="flex flex-wrap items-center gap-2">
                <p className="font-semibold text-white">{instance.name}</p>
                <Badge tone="indigo">{instance.kind}</Badge>
                {instance.isDefault ? <Badge tone="emerald">Default</Badge> : null}
                {instance.isAdult ? <Badge tone="rose">18+</Badge> : null}
                {!instance.enabled ? <Badge tone="neutral">Disabled</Badge> : null}
                {instance.apiKeySet ? <Badge tone="neutral">API Key Set</Badge> : null}
              </div>
              <p className="text-xs text-slate-400">{instance.baseUrl}</p>
              {instance.kind === 'scryer' && !instance.apiKeySet && (
                <div className="flex items-start gap-2 rounded-xl border border-amber-500/40 bg-amber-950/30 p-3 text-sm text-amber-100">
                  <AlertTriangle aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0 text-amber-300" />
                  <div>
                    <strong>API key missing</strong>
                    <p>Library sync and requests require a Scryer API key.</p>
                    <button
                      type="button"
                      className="mt-1 font-semibold text-amber-300 underline hover:text-amber-100"
                      onClick={() => {
                        loadForEdit(instance);
                        requestAnimationFrame(() => apiKeyInput.current?.focus());
                      }}
                    >
                      Add API key
                    </button>
                  </div>
                </div>
              )}
              {instance.lastTestStatus ? (
                <p
                  className={`inline-flex items-center gap-1 text-xs ${
                    instance.lastTestStatus === 'ok' ? 'text-emerald-300' : 'text-rose-300'
                  }`}
                >
                  {instance.lastTestStatus === 'ok' ? (
                    <CheckCircle2 className="h-3.5 w-3.5" />
                  ) : (
                    <XCircle className="h-3.5 w-3.5" />
                  )}
                  {testMessage(instance, instance.lastTestStatus === 'ok', instance.lastTestMessage ?? instance.lastTestStatus)}
                </p>
              ) : null}
            </div>

            <div className="flex flex-wrap items-center gap-2">
              <button
                type="button"
                disabled={testMutation.isPending}
                onClick={() => testMutation.mutate(instance)}
                className="inline-flex items-center gap-1.5 rounded-xl border border-slate-700 bg-slate-900/70 px-3 py-1.5 text-xs font-medium text-slate-200 hover:bg-slate-800"
              >
                <PlugZap className="h-3.5 w-3.5 text-indigo-300" />
                Test Connection
              </button>
              <button
                type="button"
                onClick={() => loadForEdit(instance)}
                aria-label={`Edit ${instance.name}`}
                className="rounded-xl border border-slate-700 p-1.5 text-slate-300 hover:bg-slate-800"
              >
                <Pencil className="h-4 w-4" />
              </button>
              <button
                type="button"
                onClick={() => deleteMutation.mutate(instance.id)}
                aria-label={`Delete ${instance.name}`}
                className="rounded-xl border border-slate-700 p-1.5 text-slate-400 hover:border-rose-500/50 hover:text-rose-300"
              >
                <Trash2 className="h-4 w-4" />
              </button>
            </div>
          </div>
        ))}
      </div>
    </div>
  );
}
