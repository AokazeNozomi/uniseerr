import { AlertTriangle, Loader2, Plus, RefreshCw } from 'lucide-react';
import { type RefObject } from 'react';
import {
  SERVICE_INSTANCE_KINDS,
  type InstanceOptions,
  type ServiceInstance,
  type ServiceInstanceKind,
} from '../../core/api/types';
import { ToggleSwitch } from '../../core/ui/ToggleSwitch';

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
  is4k: boolean;
  isAdult: boolean;
  defaultRootFolder: string;
  defaultQualityProfileId: string;
  defaultScryerQualityProfileId: string;
  defaultScryerLibraryId: string;
  defaultTags: string;
}

const FOUR_K_CAPABLE_KINDS: ReadonlySet<ServiceInstanceKind> = new Set([
  'radarr',
  'sonarr',
  'whisparr',
  'scryer',
]);

export function extractOrigin(rawUrl: string): string | null {
  try {
    return new URL(rawUrl).origin;
  } catch {
    return null;
  }
}

function ClearSecretCheckbox({
  checked,
  label,
  sizeClass = 'h-4 w-4',
  className = 'flex items-center gap-2',
  onToggle,
}: {
  checked: boolean;
  label: string;
  sizeClass?: string;
  className?: string;
  onToggle: (checked: boolean) => void;
}) {
  return (
    <label className={className}>
      <input
        type="checkbox"
        checked={checked}
        onChange={(event) => onToggle(event.target.checked)}
        className={`${sizeClass} accent-amber-500`}
      />
      {label}
    </label>
  );
}

export function InstanceForm({
  editing,
  values,
  originChanged,
  isPending,
  apiKeyInputRef,
  fetchedOptions,
  fetchingOptions,
  fetchOptionsError,
  onFetchOptions,
  onChange,
  onCancelEdit,
  onSubmit,
}: {
  editing: ServiceInstance | null;
  values: InstanceFormValues;
  originChanged: boolean;
  isPending: boolean;
  apiKeyInputRef: RefObject<HTMLInputElement | null>;
  fetchedOptions?: InstanceOptions | null;
  fetchingOptions?: boolean;
  fetchOptionsError?: string | null;
  onFetchOptions?: () => void;
  onChange: (patch: Partial<InstanceFormValues>) => void;
  onCancelEdit: () => void;
  onSubmit: () => void;
}) {
  const supportsOptions = FOUR_K_CAPABLE_KINDS.has(values.kind);
  const isScryer = values.kind === 'scryer';
  return (
    <form
      onSubmit={(event) => {
        event.preventDefault();
        onSubmit();
      }}
      className="space-y-4"
    >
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
            className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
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
            className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30 disabled:opacity-60"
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
            className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
          />
        </div>

        <div className="md:col-span-2">
          <label
            htmlFor="instance-public-url"
            className="mb-1 block text-xs font-medium text-slate-300"
          >
            Public URL (optional)
          </label>
          <input
            id="instance-public-url"
            type="url"
            value={values.publicUrl}
            onChange={(event) => onChange({ publicUrl: event.target.value })}
            placeholder="https://inkarr.example.com"
            className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white placeholder-slate-500 transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
          />
        </div>

        {originChanged ? (
          <div
            role="alert"
            className="space-y-2.5 rounded-xl border border-amber-500/40 bg-amber-950/30 p-3 text-xs text-amber-100 md:col-span-2"
          >
            <div className="flex items-start gap-2.5">
              <AlertTriangle className="mt-0.5 h-4 w-4 shrink-0 text-amber-300" aria-hidden="true" />
              <span>
                Origin change detected: changing the server host or port clears stored trust.
                Please re-enter or explicitly clear the API key and webhook secret to prevent
                sending credentials to a new origin.
              </span>
            </div>
            {editing?.apiKeySet || editing?.webhookSecretSet ? (
              <div className="flex flex-wrap gap-4 pl-6 text-amber-50">
                {editing.apiKeySet ? (
                  <ClearSecretCheckbox
                    checked={values.clearApiKey}
                    label="Clear stored API key"
                    onToggle={(checked) =>
                      onChange({ clearApiKey: checked, ...(checked ? { apiKey: '' } : {}) })
                    }
                  />
                ) : null}
                {editing.webhookSecretSet ? (
                  <ClearSecretCheckbox
                    checked={values.clearWebhookSecret}
                    label="Clear stored webhook secret"
                    onToggle={(checked) =>
                      onChange({
                        clearWebhookSecret: checked,
                        ...(checked ? { webhookSecret: '' } : {}),
                      })
                    }
                  />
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
            className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white placeholder-slate-500 transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30 disabled:opacity-60"
          />
          {editing?.apiKeySet && !originChanged ? (
            <ClearSecretCheckbox
              checked={values.clearApiKey}
              label="Clear stored API key"
              sizeClass="h-3.5 w-3.5"
              className="mt-1.5 flex items-center gap-2 text-xs text-slate-300"
              onToggle={(checked) =>
                onChange({ clearApiKey: checked, ...(checked ? { apiKey: '' } : {}) })
              }
            />
          ) : null}
          {values.kind === 'scryer' ? (
            <p id="scryer-key-help" className="mt-1 text-xs text-slate-300">
              Scryer requires an API key for requests. Test Connection only checks server health.
            </p>
          ) : null}
        </div>

        <div>
          <label
            htmlFor="instance-webhook-secret"
            className="mb-1 block text-xs font-medium text-slate-300"
          >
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
            className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white placeholder-slate-500 transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30 disabled:opacity-60"
          />
          {editing?.webhookSecretSet && !originChanged ? (
            <ClearSecretCheckbox
              checked={values.clearWebhookSecret}
              label="Clear stored webhook secret"
              sizeClass="h-3.5 w-3.5"
              className="mt-1.5 flex items-center gap-2 text-xs text-slate-300"
              onToggle={(checked) =>
                onChange({
                  clearWebhookSecret: checked,
                  ...(checked ? { webhookSecret: '' } : {}),
                })
              }
            />
          ) : null}
        </div>
      </div>

      <div className="space-y-3 rounded-xl border border-slate-800 bg-[#0b0f19]/60 p-3.5">
        <div className="flex items-center justify-between gap-3">
          <label htmlFor="instance-enabled" className="text-sm text-slate-200">
            Enabled
          </label>
          <ToggleSwitch
            id="instance-enabled"
            size="sm"
            checked={values.enabled}
            onChange={(nextChecked) => onChange({ enabled: nextChecked })}
            label="Enabled"
          />
        </div>
        <div className="flex items-center justify-between gap-3 border-t border-slate-800 pt-3">
          <label htmlFor="instance-default" className="text-sm text-slate-200">
            Default for type
          </label>
          <ToggleSwitch
            id="instance-default"
            size="sm"
            checked={values.isDefault}
            onChange={(nextChecked) => onChange({ isDefault: nextChecked })}
            label="Default for type"
          />
        </div>
        <div className="flex items-center justify-between gap-3 border-t border-slate-800 pt-3">
          <label htmlFor="instance-adult" className="text-sm text-slate-200">
            18+ / Adult instance
          </label>
          <ToggleSwitch
            id="instance-adult"
            size="sm"
            checked={values.isAdult}
            onChange={(nextChecked) => onChange({ isAdult: nextChecked })}
            label="18+ / Adult instance"
          />
        </div>
        {supportsOptions ? (
          <div className="flex items-center justify-between gap-3 border-t border-slate-800 pt-3">
            <label htmlFor="instance-4k" className="text-sm text-slate-200">
              4K Instance
            </label>
            <ToggleSwitch
              id="instance-4k"
              size="sm"
              checked={values.is4k}
              onChange={(nextChecked) => onChange({ is4k: nextChecked })}
              label="4K Instance"
            />
          </div>
        ) : null}
      </div>

      {supportsOptions && editing ? (
        <div className="space-y-3 rounded-xl border border-slate-800 bg-[#0b0f19]/60 p-3.5">
          <div className="flex flex-wrap items-center justify-between gap-2">
            <div>
              <h3 className="text-xs font-semibold uppercase tracking-wider text-slate-300">
                Routing Defaults
              </h3>
              <p className="text-xs text-slate-400">
                Load folders, quality profiles, tags, and libraries from this instance.
              </p>
            </div>
            <button
              type="button"
              disabled={fetchingOptions || isPending}
              onClick={onFetchOptions}
              className="inline-flex items-center gap-1.5 rounded-xl border border-slate-700 bg-[#141c2f] px-3 py-1.5 text-xs font-medium text-slate-200 transition hover:bg-slate-800 disabled:opacity-50"
            >
              <RefreshCw
                className={`h-3.5 w-3.5 text-sky-300 ${fetchingOptions ? 'animate-spin' : ''}`}
                aria-hidden="true"
              />
              {fetchingOptions ? 'Fetching…' : 'Fetch Options'}
            </button>
          </div>

          {fetchOptionsError ? (
            <p role="alert" className="text-xs text-rose-300">
              {fetchOptionsError}
            </p>
          ) : null}

          <div className="grid gap-3 md:grid-cols-2">
            {isScryer ? (
              <div>
                <label
                  htmlFor="instance-default-library"
                  className="mb-1 block text-xs font-medium text-slate-300"
                >
                  Default Library
                </label>
                {fetchedOptions?.libraries && fetchedOptions.libraries.length > 0 ? (
                  <select
                    id="instance-default-library"
                    value={values.defaultScryerLibraryId}
                    onChange={(event) =>
                      onChange({ defaultScryerLibraryId: event.target.value })
                    }
                    className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
                  >
                    <option value="">Use instance default</option>
                    {fetchedOptions.libraries.map((lib) => (
                      <option key={lib.id} value={lib.id}>
                        {lib.name}
                      </option>
                    ))}
                  </select>
                ) : (
                  <input
                    id="instance-default-library"
                    value={values.defaultScryerLibraryId}
                    onChange={(event) =>
                      onChange({ defaultScryerLibraryId: event.target.value })
                    }
                    placeholder="Library ID (optional)"
                    className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white placeholder-slate-500 transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
                  />
                )}
              </div>
            ) : (
              <div>
                <label
                  htmlFor="instance-default-root-folder"
                  className="mb-1 block text-xs font-medium text-slate-300"
                >
                  Default Root Folder
                </label>
                {fetchedOptions?.rootFolders && fetchedOptions.rootFolders.length > 0 ? (
                  <select
                    id="instance-default-root-folder"
                    value={values.defaultRootFolder}
                    onChange={(event) => onChange({ defaultRootFolder: event.target.value })}
                    className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
                  >
                    <option value="">Use first available</option>
                    {fetchedOptions.rootFolders.map((folder) => (
                      <option key={folder.path} value={folder.path}>
                        {folder.path}
                      </option>
                    ))}
                  </select>
                ) : (
                  <input
                    id="instance-default-root-folder"
                    value={values.defaultRootFolder}
                    onChange={(event) => onChange({ defaultRootFolder: event.target.value })}
                    placeholder="/movies"
                    className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white placeholder-slate-500 transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
                  />
                )}
              </div>
            )}

            <div>
              <label
                htmlFor="instance-default-quality-profile"
                className="mb-1 block text-xs font-medium text-slate-300"
              >
                Default Quality Profile
              </label>
              {fetchedOptions?.qualityProfiles && fetchedOptions.qualityProfiles.length > 0 ? (
                <select
                  id="instance-default-quality-profile"
                  value={
                    isScryer ? values.defaultScryerQualityProfileId : values.defaultQualityProfileId
                  }
                  onChange={(event) =>
                    onChange(
                      isScryer
                        ? { defaultScryerQualityProfileId: event.target.value }
                        : { defaultQualityProfileId: event.target.value },
                    )
                  }
                  className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
                >
                  <option value="">Use default</option>
                  {fetchedOptions.qualityProfiles.map((profile) => (
                    <option key={String(profile.id)} value={String(profile.id)}>
                      {profile.name}
                    </option>
                  ))}
                </select>
              ) : (
                <input
                  id="instance-default-quality-profile"
                  value={
                    isScryer ? values.defaultScryerQualityProfileId : values.defaultQualityProfileId
                  }
                  onChange={(event) =>
                    onChange(
                      isScryer
                        ? { defaultScryerQualityProfileId: event.target.value }
                        : { defaultQualityProfileId: event.target.value },
                    )
                  }
                  placeholder={isScryer ? 'Profile ID' : 'Profile ID (numeric)'}
                  className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white placeholder-slate-500 transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
                />
              )}
            </div>

            <div className="md:col-span-2">
              <label
                htmlFor="instance-default-tags"
                className="mb-1 block text-xs font-medium text-slate-300"
              >
                Default Tags
              </label>
              <input
                id="instance-default-tags"
                value={values.defaultTags}
                onChange={(event) => onChange({ defaultTags: event.target.value })}
                placeholder="anime, requested (comma-separated)"
                className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white placeholder-slate-500 transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
              />
              {fetchedOptions?.tags && fetchedOptions.tags.length > 0 ? (
                <p className="mt-1 text-[11px] text-slate-400">
                  Available: {fetchedOptions.tags.map((tag) => tag.label).join(', ')}
                </p>
              ) : null}
            </div>
          </div>
        </div>
      ) : null}

      <div className="flex justify-end gap-2.5 pt-2">
        <button
          type="button"
          disabled={isPending}
          onClick={onCancelEdit}
          className="rounded-xl border border-slate-700 bg-slate-900/60 px-4 py-2 text-sm font-medium text-slate-200 transition hover:bg-slate-800 disabled:opacity-50"
        >
          Cancel
        </button>
        <button
          type="submit"
          disabled={isPending}
          className="inline-flex items-center gap-1.5 rounded-xl bg-sky-600 px-4 py-2 text-sm font-semibold text-white transition hover:bg-sky-500 disabled:opacity-60"
        >
          {isPending ? (
            <Loader2 className="h-4 w-4 animate-spin" aria-hidden="true" />
          ) : (
            <Plus className="h-4 w-4" aria-hidden="true" />
          )}
          {editing ? 'Save Changes' : 'Add Instance'}
        </button>
      </div>
    </form>
  );
}
