import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { BookOpen, ExternalLink, Loader2, RotateCcw, Save, ShieldAlert } from 'lucide-react';
import { useMemo, useState } from 'react';
import { useNavigate, useParams } from 'react-router-dom';
import { useAuth } from '../../app/AuthGate';
import { apiFetch, ApiError } from '../../core/api/client';
import { invalidateAdultScopedQueries } from '../../core/api/invalidate';
import { MEDIA_DOMAINS, type AppSettings, type MediaDomain } from '../../core/api/types';
import { EmptyState } from '../../core/ui/EmptyState';
import { LoadingState } from '../../core/ui/LoadingState';
import { QueryErrorBanner } from '../../core/ui/QueryErrorBanner';
import { ToggleSwitch } from '../../core/ui/ToggleSwitch';
import { useToast } from '../../core/ui/ToastProvider';
import { BlocklistSection } from './BlocklistSection';
import { InstancesSection } from './InstancesSection';
import { OverrideRulesSection } from './OverrideRulesSection';
import { UsersSection } from './UsersSection';

type SettingsTab = 'general' | 'instances' | 'users' | 'overrides' | 'blocklist';

function resolveTab(raw?: string): SettingsTab {
  if (raw === 'instances' || raw === 'users' || raw === 'overrides' || raw === 'blocklist') {
    return raw;
  }
  return 'general';
}

function sameDomains(a: readonly MediaDomain[], b: readonly MediaDomain[]): boolean {
  if (a.length !== b.length) {
    return false;
  }
  const setA = new Set(a);
  return b.every((domain) => setA.has(domain));
}

export function AdminSettingsPage() {
  const auth = useAuth();
  const queryClient = useQueryClient();
  const { pushToast } = useToast();
  const params = useParams<{ tab?: string }>();
  const navigate = useNavigate();
  const tab = resolveTab(params.tab);

  const [allowAdultDraft, setAllowAdultDraft] = useState<boolean | null>(null);
  const [enabledDomainsDraft, setEnabledDomainsDraft] = useState<MediaDomain[] | null>(null);
  const [defaultQuotaDraft, setDefaultQuotaDraft] = useState<string | null>(null);
  const [defaultQuotaError, setDefaultQuotaError] = useState<string | null>(null);
  const [sfwWebhookUrl, setSfwWebhookUrl] = useState('');
  const [adultWebhookUrl, setAdultWebhookUrl] = useState('');
  const [webhookSecret, setWebhookSecret] = useState('');

  const isAdmin = auth.user?.role === 'admin';

  const settingsQuery = useQuery({
    queryKey: ['admin-settings'],
    enabled: isAdmin,
    queryFn: () => apiFetch<AppSettings>('/api/v1/settings'),
  });

  const savedSettings = settingsQuery.data;
  const allowAdultContent = allowAdultDraft ?? savedSettings?.allowAdultContent ?? false;
  const enabledDomains = useMemo(
    () => enabledDomainsDraft ?? savedSettings?.enabledDomains ?? [],
    [enabledDomainsDraft, savedSettings?.enabledDomains],
  );
  const defaultQuotaText = defaultQuotaDraft ?? String(savedSettings?.defaultQuota ?? 10);

  const isDirty = useMemo(() => {
    if (!savedSettings) {
      return false;
    }
    const adultChanged =
      allowAdultDraft !== null && allowAdultDraft !== savedSettings.allowAdultContent;
    const domainsChanged =
      enabledDomainsDraft !== null && !sameDomains(enabledDomainsDraft, savedSettings.enabledDomains);
    const quotaChanged =
      defaultQuotaDraft !== null && defaultQuotaDraft.trim() !== String(savedSettings.defaultQuota);
    const webhooksChanged =
      sfwWebhookUrl.trim().length > 0 ||
      adultWebhookUrl.trim().length > 0 ||
      webhookSecret.trim().length > 0;
    return adultChanged || domainsChanged || quotaChanged || webhooksChanged;
  }, [
    savedSettings,
    allowAdultDraft,
    enabledDomainsDraft,
    defaultQuotaDraft,
    sfwWebhookUrl,
    adultWebhookUrl,
    webhookSecret,
  ]);

  function resetDrafts() {
    setAllowAdultDraft(null);
    setEnabledDomainsDraft(null);
    setDefaultQuotaDraft(null);
    setDefaultQuotaError(null);
    setSfwWebhookUrl('');
    setAdultWebhookUrl('');
    setWebhookSecret('');
  }

  const saveSettingsMutation = useMutation({
    mutationFn: (defaultQuota: number) => {
      const payload: Record<string, unknown> = {
        allowAdultContent,
        enabledDomains,
        defaultQuota,
      };
      if (sfwWebhookUrl.trim().length > 0) {
        payload.sfwWebhookUrl = sfwWebhookUrl.trim();
      }
      if (adultWebhookUrl.trim().length > 0) {
        payload.adultWebhookUrl = adultWebhookUrl.trim();
      }
      if (webhookSecret.trim().length > 0) {
        payload.webhookSecret = webhookSecret.trim();
      }
      return apiFetch<AppSettings>('/api/v1/settings', {
        method: 'PATCH',
        body: JSON.stringify(payload),
      });
    },
    onSuccess: async (saved) => {
      queryClient.setQueryData(['admin-settings'], saved);
      resetDrafts();
      pushToast('Settings saved', 'success');
      await Promise.all([
        queryClient.invalidateQueries({ queryKey: ['admin-settings'] }),
        invalidateAdultScopedQueries(queryClient),
      ]);
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Unable to save settings', 'error');
    },
  });

  if (!isAdmin) {
    return (
      <EmptyState
        icon={ShieldAlert}
        title="Administrator Access Required"
        description="Only administrators can modify global settings, service instances, or user permissions."
      />
    );
  }

  function toggleDomain(domain: MediaDomain, nextChecked: boolean) {
    setEnabledDomainsDraft((previous) => {
      const current = previous ?? savedSettings?.enabledDomains ?? [];
      if (nextChecked) {
        return current.includes(domain) ? current : [...current, domain];
      }
      return current.filter((entry) => entry !== domain);
    });
  }

  function parseNonNegativeSafeInteger(raw: string): number | null {
    if (!/^\d+$/.test(raw)) {
      return null;
    }
    const parsed = Number(raw);
    return Number.isSafeInteger(parsed) ? parsed : null;
  }

  function handleSaveSettings(event: React.FormEvent) {
    event.preventDefault();
    const parsed = parseNonNegativeSafeInteger(defaultQuotaText.trim());
    if (parsed === null) {
      setDefaultQuotaError('Default weekly request quota must be a non-negative integer.');
      return;
    }
    setDefaultQuotaError(null);
    saveSettingsMutation.mutate(parsed);
  }

  return (
    <div className="space-y-6">
      <div className="flex flex-wrap items-center justify-between gap-4">
        <h1 className="text-2xl font-bold tracking-tight text-white">Settings</h1>

        <div className="flex flex-wrap gap-2">
          <a
            href="/api-docs"
            target="_blank"
            rel="noreferrer noopener"
            className="inline-flex items-center gap-1.5 rounded-xl border border-sky-500/40 bg-sky-500/15 px-3.5 py-2 text-xs font-semibold text-sky-200 transition hover:bg-sky-500/25"
          >
            <BookOpen className="h-3.5 w-3.5" aria-hidden="true" />
            API Docs
          </a>
          <a
            href="https://aokazenozomi.github.io/uniseerr/"
            target="_blank"
            rel="noreferrer noopener"
            className="inline-flex items-center gap-1.5 rounded-xl border border-slate-700 bg-[#141c2f] px-3.5 py-2 text-xs font-semibold text-slate-200 transition hover:bg-slate-800"
          >
            <ExternalLink className="h-3.5 w-3.5" aria-hidden="true" />
            Documentation
          </a>
        </div>
      </div>

      <div className="flex flex-wrap gap-2 border-b border-slate-800 pb-3" role="tablist">
        {(
          [
            ['general', 'General & Webhooks'],
            ['instances', 'Service Instances'],
            ['users', 'Users & Quotas'],
            ['overrides', 'Override Rules'],
            ['blocklist', 'Blocklist'],
          ] as const
        ).map(([id, label]) => (
          <button
            key={id}
            type="button"
            role="tab"
            aria-selected={tab === id}
            onClick={() => navigate(id === 'general' ? '/settings/general' : `/settings/${id}`)}
            className={`rounded-xl px-4 py-2 text-sm font-medium transition ${
              tab === id
                ? 'bg-sky-600 text-white'
                : 'text-slate-400 hover:bg-slate-800 hover:text-white'
            }`}
          >
            {label}
          </button>
        ))}
      </div>

      {tab === 'general' ? (
        settingsQuery.isLoading ? (
          <LoadingState label="Loading settings…" />
        ) : settingsQuery.isError ? (
          <QueryErrorBanner
            error={settingsQuery.error}
            fallbackMessage="Unable to load global settings."
            onRetry={() => void settingsQuery.refetch()}
          />
        ) : (
          <form onSubmit={handleSaveSettings} className="space-y-6 pb-20">
            <section className="space-y-4 rounded-2xl border border-slate-800/90 bg-[#141c2f] p-6">
              <h2 className="text-base font-semibold text-white">Adult Content Policy</h2>
              <div className="flex items-start justify-between gap-4">
                <label htmlFor="allow-adult-content" className="text-sm text-slate-200">
                  <span className="font-medium">Allow Adult Content (18+)</span>
                  <span className="mt-0.5 block text-xs text-slate-400">
                    Disabled (SFW) by default. Even when enabled globally, each user must also have{' '}
                    <code className="rounded bg-slate-800 px-1">allowAdult</code> enabled.
                  </span>
                </label>
                <ToggleSwitch
                  id="allow-adult-content"
                  checked={allowAdultContent}
                  onChange={(nextChecked) => setAllowAdultDraft(nextChecked)}
                  label="Allow Adult Content (18+)"
                />
              </div>
            </section>

            <section className="space-y-4 rounded-2xl border border-slate-800/90 bg-[#141c2f] p-6">
              <h2 className="text-base font-semibold text-white">Enabled Media Domains &amp; Quotas</h2>
              <div className="grid gap-2.5 sm:grid-cols-2 lg:grid-cols-5">
                {MEDIA_DOMAINS.map((domain) => {
                  const switchId = `domain-toggle-${domain.value}`;
                  return (
                    <div
                      key={domain.value}
                      className="flex items-center justify-between gap-2 rounded-xl border border-slate-700/80 bg-[#0b0f19] px-3.5 py-2.5"
                    >
                      <label htmlFor={switchId} className="text-sm font-medium text-slate-200">
                        {domain.label}
                      </label>
                      <ToggleSwitch
                        id={switchId}
                        size="sm"
                        checked={enabledDomains.includes(domain.value)}
                        onChange={(nextChecked) => toggleDomain(domain.value, nextChecked)}
                        label={domain.label}
                      />
                    </div>
                  );
                })}
              </div>
              <div className="max-w-xs pt-1">
                <label
                  htmlFor="default-quota"
                  className="mb-1 block text-xs font-medium text-slate-300"
                >
                  Default Weekly Request Quota
                </label>
                <input
                  id="default-quota"
                  type="number"
                  min={0}
                  value={defaultQuotaText}
                  onChange={(event) => {
                    setDefaultQuotaDraft(event.target.value);
                    if (defaultQuotaError) {
                      setDefaultQuotaError(null);
                    }
                  }}
                  onBlur={() => {
                    if (parseNonNegativeSafeInteger(defaultQuotaText.trim()) === null) {
                      setDefaultQuotaError(
                        'Default weekly request quota must be a non-negative integer.',
                      );
                    }
                  }}
                  className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2 text-sm text-white transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
                />
                {defaultQuotaError ? (
                  <p role="alert" className="mt-1 text-xs text-rose-300">
                    {defaultQuotaError}
                  </p>
                ) : null}
              </div>
            </section>

            <section className="space-y-4 rounded-2xl border border-slate-800/90 bg-[#141c2f] p-6">
              <h2 className="text-base font-semibold text-white">Notification Webhooks</h2>
              <p className="text-xs text-slate-400">
                Separate SFW and Adult channels keep 18+ notifications isolated. Existing URLs and
                secrets are write-only and never echoed back.
              </p>

              <div className="grid gap-4 md:grid-cols-2">
                <div>
                  <label
                    htmlFor="sfw-webhook"
                    className="mb-1 block text-xs font-medium text-slate-300"
                  >
                    SFW Notification Webhook URL
                  </label>
                  <input
                    id="sfw-webhook"
                    type="password"
                    autoComplete="off"
                    value={sfwWebhookUrl}
                    onChange={(event) => setSfwWebhookUrl(event.target.value)}
                    placeholder={
                      savedSettings?.sfwWebhookUrlSet
                        ? 'Stored — leave blank to keep'
                        : 'https://hooks.example.com/sfw'
                    }
                    className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2 text-sm text-white placeholder-slate-500 transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
                  />
                </div>

                <div>
                  <label
                    htmlFor="adult-webhook"
                    className="mb-1 block text-xs font-medium text-slate-300"
                  >
                    Adult (18+) Notification Webhook URL
                  </label>
                  <input
                    id="adult-webhook"
                    type="password"
                    autoComplete="off"
                    value={adultWebhookUrl}
                    onChange={(event) => setAdultWebhookUrl(event.target.value)}
                    placeholder={
                      savedSettings?.adultWebhookUrlSet
                        ? 'Stored — leave blank to keep'
                        : 'https://hooks.example.com/adult'
                    }
                    className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2 text-sm text-white placeholder-slate-500 transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
                  />
                </div>

                <div className="md:col-span-2">
                  <label
                    htmlFor="webhook-secret"
                    className="mb-1 block text-xs font-medium text-slate-300"
                  >
                    Outbound Webhook Signing Secret
                  </label>
                  <input
                    id="webhook-secret"
                    type="password"
                    autoComplete="off"
                    value={webhookSecret}
                    onChange={(event) => setWebhookSecret(event.target.value)}
                    placeholder={
                      savedSettings?.webhookSecretSet
                        ? 'Stored — leave blank to keep'
                        : 'Optional HMAC-SHA256 secret'
                    }
                    className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2 text-sm text-white placeholder-slate-500 transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
                  />
                </div>
              </div>
            </section>

            {isDirty ? (
              <div
                role="region"
                aria-label="Unsaved changes"
                className="sticky bottom-20 z-10 flex flex-wrap items-center justify-between gap-3 rounded-2xl border border-sky-500/40 bg-[#0f1524]/95 px-5 py-3 shadow-2xl shadow-slate-950/70 backdrop-blur lg:bottom-4"
              >
                <p className="text-sm font-medium text-sky-100">You have unsaved changes.</p>
                <div className="flex items-center gap-2.5">
                  <button
                    type="button"
                    disabled={saveSettingsMutation.isPending}
                    onClick={resetDrafts}
                    className="inline-flex items-center gap-1.5 rounded-xl border border-slate-700 bg-slate-900/70 px-4 py-2 text-sm font-medium text-slate-200 transition hover:bg-slate-800 disabled:opacity-50"
                  >
                    <RotateCcw className="h-4 w-4" aria-hidden="true" />
                    Reset
                  </button>
                  <button
                    type="submit"
                    disabled={saveSettingsMutation.isPending}
                    className="inline-flex items-center gap-2 rounded-xl bg-sky-600 px-5 py-2 text-sm font-semibold text-white transition hover:bg-sky-500 disabled:opacity-60"
                  >
                    {saveSettingsMutation.isPending ? (
                      <Loader2 className="h-4 w-4 animate-spin" aria-hidden="true" />
                    ) : (
                      <Save className="h-4 w-4" aria-hidden="true" />
                    )}
                    Save Settings
                  </button>
                </div>
              </div>
            ) : null}
          </form>
        )
      ) : tab === 'instances' ? (
        <InstancesSection />
      ) : tab === 'users' ? (
        <UsersSection />
      ) : tab === 'overrides' ? (
        <OverrideRulesSection />
      ) : (
        <BlocklistSection />
      )}
    </div>
  );
}
