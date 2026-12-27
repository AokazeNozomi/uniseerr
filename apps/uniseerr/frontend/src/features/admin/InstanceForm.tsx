import { AlertTriangle, Loader2, Plus } from 'lucide-react';
import { type RefObject } from 'react';
import {
  SERVICE_INSTANCE_KINDS,
  type ServiceInstance,
  type ServiceInstanceKind,
} from '../../core/api/types';

export interface InstanceFormValues {
  name: string;
  kind: ServiceInstanceKind;
  baseUrl: string;
  publicUrl: string;
  apiKey: string;
  webhookSecret: string;
  clearApiKey: boolean;
  clearWebhookSecret: boolean;
  enabled: boolean;
  isDefault: boolean;
  isAdult: boolean;
}

export function extractOrigin(rawUrl: string): string | null {
  try {
    return new URL(rawUrl).origin;
  } catch {
    return null;
  }
}

export function InstanceForm({
  editing,
  values,
  originChanged,
  isPending,
  apiKeyInputRef,
  onChange,
  onCancelEdit,
  onSubmit,
}: {
  editing: ServiceInstance | null;
  values: InstanceFormValues;
  originChanged: boolean;
  isPending: boolean;
  apiKeyInputRef: RefObject<HTMLInputElement | null>;
  onChange: (patch: Partial<InstanceFormValues>) => void;
  onCancelEdit: () => void;
  onSubmit: () => void;
}) {
  return (
    <form
      onSubmit={(event) => {
        event.preventDefault();
        onSubmit();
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
            onClick={onCancelEdit}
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
            value={values.name}
            onChange={(event) => onChange({ name: event.target.value })}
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
            value={values.kind}
            disabled={Boolean(editing)}
            onChange={(event) => onChange({ kind: event.target.value as ServiceInstanceKind })}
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
            value={values.baseUrl}
            onChange={(event) => onChange({ baseUrl: event.target.value })}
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
            value={values.publicUrl}
            onChange={(event) => onChange({ publicUrl: event.target.value })}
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
                      checked={values.clearApiKey}
                      onChange={(event) => {
                        const checked = event.target.checked;
                        onChange({ clearApiKey: checked, ...(checked ? { apiKey: '' } : {}) });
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
                      checked={values.clearWebhookSecret}
                      onChange={(event) => {
                        const checked = event.target.checked;
                        onChange({
                          clearWebhookSecret: checked,
                          ...(checked ? { webhookSecret: '' } : {}),
                        });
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
            ref={apiKeyInputRef}
            aria-describedby={values.kind === 'scryer' ? 'scryer-key-help' : undefined}
            type="password"
            autoComplete="off"
            disabled={values.clearApiKey}
            value={values.apiKey}
            onChange={(event) => onChange({ apiKey: event.target.value })}
            placeholder={
              values.clearApiKey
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
                checked={values.clearApiKey}
                onChange={(event) => {
                  const checked = event.target.checked;
                  onChange({ clearApiKey: checked, ...(checked ? { apiKey: '' } : {}) });
                }}
                className="h-3.5 w-3.5 accent-amber-500"
              />
              Clear stored API key
            </label>
          ) : null}
          {values.kind === 'scryer' && (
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
            disabled={values.clearWebhookSecret}
            value={values.webhookSecret}
            onChange={(event) => onChange({ webhookSecret: event.target.value })}
            placeholder={
              values.clearWebhookSecret
                ? 'Will be cleared on save'
                : editing?.webhookSecretSet && !originChanged
                  ? 'Stored — leave blank to keep'
                  : 'Optional HMAC secret'
            }
            className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white placeholder-slate-500 focus:border-indigo-500 focus:outline-none disabled:opacity-60"
          />
          {editing?.webhookSecretSet && !originChanged ? (
            <label className="mt-1.5 flex items-center gap-2 text-xs text-slate-300">
              <input
                type="checkbox"
                checked={values.clearWebhookSecret}
                onChange={(event) => {
                  const checked = event.target.checked;
                  onChange({
                    clearWebhookSecret: checked,
                    ...(checked ? { webhookSecret: '' } : {}),
                  });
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
              checked={values.enabled}
              onChange={(event) => onChange({ enabled: event.target.checked })}
              className="h-4 w-4 accent-indigo-500"
            />
            Enabled
          </label>
          <label className="flex items-center gap-2">
            <input
              type="checkbox"
              checked={values.isDefault}
              onChange={(event) => onChange({ isDefault: event.target.checked })}
              className="h-4 w-4 accent-indigo-500"
            />
            Default for type
          </label>
          <label className="flex items-center gap-2">
            <input
              type="checkbox"
              checked={values.isAdult}
              onChange={(event) => onChange({ isAdult: event.target.checked })}
              className="h-4 w-4 accent-rose-500"
            />
            18+ / Adult instance
          </label>
        </div>

        <button
          type="submit"
          disabled={isPending}
          className="inline-flex items-center gap-1.5 rounded-xl bg-indigo-600 px-4 py-2 text-sm font-semibold text-white hover:bg-indigo-500 disabled:opacity-60"
        >
          {isPending ? <Loader2 className="h-4 w-4 animate-spin" /> : <Plus className="h-4 w-4" />}
          {editing ? 'Save Changes' : 'Add Instance'}
        </button>
      </div>
    </form>
  );
}
