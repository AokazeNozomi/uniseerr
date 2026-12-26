import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { BookOpen, ExternalLink, Loader2, Save, ShieldAlert } from 'lucide-react';
import { useEffect, useState } from 'react';
import { useAuth } from '../../app/AuthGate';
import { apiFetch, ApiError } from '../../core/api/client';
import { MEDIA_DOMAINS, type AppSettings, type MediaDomain } from '../../core/api/types';
import { EmptyState } from '../../core/ui/EmptyState';
import { useToast } from '../../core/ui/ToastProvider';
import { InstancesSection } from './InstancesSection';
import { UsersSection } from './UsersSection';

type SettingsTab = 'general' | 'instances' | 'users';

export function AdminSettingsPage() {
  const auth = useAuth();
  const queryClient = useQueryClient();
  const { pushToast } = useToast();
  const [tab, setTab] = useState<SettingsTab>('general');

  const [allowAdultContent, setAllowAdultContent] = useState(false);
  const [enabledDomains, setEnabledDomains] = useState<MediaDomain[]>([]);
  const [defaultQuota, setDefaultQuota] = useState(10);
  const [sfwWebhookUrl, setSfwWebhookUrl] = useState('');
  const [adultWebhookUrl, setAdultWebhookUrl] = useState('');
  const [webhookSecret, setWebhookSecret] = useState('');

  const isAdmin = auth.user?.role === 'admin';

  const settingsQuery = useQuery({
    queryKey: ['admin-settings'],
    enabled: isAdmin,
    queryFn: () => apiFetch<AppSettings>('/api/v1/settings'),
  });

  useEffect(() => {
    if (!settingsQuery.data) {
      return;
    }
    setAllowAdultContent(settingsQuery.data.allowAdultContent);
    setEnabledDomains(settingsQuery.data.enabledDomains);
    setDefaultQuota(settingsQuery.data.defaultQuota);
  }, [settingsQuery.data]);

  const saveSettingsMutation = useMutation({
    mutationFn: () => {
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
    onSuccess: async () => {
      setSfwWebhookUrl('');
      setAdultWebhookUrl('');
      setWebhookSecret('');
      pushToast('Settings saved', 'success');
      await Promise.all([
        queryClient.invalidateQueries({ queryKey: ['admin-settings'] }),
        queryClient.invalidateQueries({ queryKey: ['auth-status'] }),
        queryClient.invalidateQueries({ queryKey: ['discover'] }),
        queryClient.invalidateQueries({ queryKey: ['search'] }),
        queryClient.invalidateQueries({ queryKey: ['library'] }),
        queryClient.invalidateQueries({ queryKey: ['requests'] }),
        queryClient.invalidateQueries({ queryKey: ['watch-rules'] }),
        queryClient.invalidateQueries({ queryKey: ['provider-purchases'] }),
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

  function toggleDomain(domain: MediaDomain) {
    setEnabledDomains((previous) =>
      previous.includes(domain) ? previous.filter((entry) => entry !== domain) : [...previous, domain],
    );
  }

  return (
    <div className="space-y-6">
      <div className="flex flex-wrap items-center justify-between gap-4">
        <div>
          <h1 className="text-2xl font-bold tracking-tight text-white">Settings</h1>
          <p className="mt-1 text-sm text-slate-400">
            Configure adult policy, connected *arr and media server instances, webhooks, and users.
          </p>
        </div>

        <div className="flex flex-wrap gap-2">
          <a
            href="/api-docs"
            target="_blank"
            rel="noreferrer noopener"
            className="inline-flex items-center gap-1.5 rounded-xl border border-indigo-500/40 bg-indigo-500/15 px-3.5 py-2 text-xs font-semibold text-indigo-200 hover:bg-indigo-500/25"
          >
            <BookOpen className="h-3.5 w-3.5" />
            API Docs
          </a>
          <a
            href="https://aokazenozomi.github.io/uniseerr/"
            target="_blank"
            rel="noreferrer noopener"
            className="inline-flex items-center gap-1.5 rounded-xl border border-slate-700 bg-[#141c2f] px-3.5 py-2 text-xs font-semibold text-slate-200 hover:bg-slate-800"
          >
            <ExternalLink className="h-3.5 w-3.5" />
            Documentation
          </a>
        </div>
      </div>

      <div className="flex gap-2 border-b border-slate-800 pb-3" role="tablist">
        {(
          [
            ['general', 'General & Webhooks'],
            ['instances', 'Service Instances'],
            ['users', 'Users & Quotas'],
          ] as const
        ).map(([id, label]) => (
          <button
            key={id}
            type="button"
            role="tab"
            aria-selected={tab === id}
            onClick={() => setTab(id)}
            className={`rounded-xl px-4 py-2 text-sm font-medium transition ${
              tab === id
                ? 'bg-indigo-600 text-white'
                : 'text-slate-400 hover:bg-slate-800 hover:text-white'
            }`}
          >
            {label}
          </button>
        ))}
      </div>

      {tab === 'general' ? (
        settingsQuery.isLoading ? (
          <div className="flex items-center justify-center py-12 text-slate-400">
            <Loader2 className="mr-2 h-5 w-5 animate-spin text-indigo-400" />
            Loading settings…
          </div>
        ) : settingsQuery.isError ? (
          <div
            role="alert"
            className="flex flex-col items-center gap-3 rounded-2xl border border-rose-500/40 bg-rose-950/30 p-8 text-center"
          >
            <ShieldAlert className="h-8 w-8 text-rose-400" />
            <p className="text-sm text-rose-100">
              {settingsQuery.error instanceof ApiError
                ? settingsQuery.error.message
                : 'Unable to load global settings.'}
            </p>
            <button
              type="button"
              onClick={() => void settingsQuery.refetch()}
              className="rounded-xl bg-indigo-600 px-4 py-2 text-xs font-semibold text-white hover:bg-indigo-500"
            >
              Retry
            </button>
          </div>
        ) : (
          <form
            onSubmit={(event) => {
              event.preventDefault();
              saveSettingsMutation.mutate();
            }}
            className="space-y-6"
          >
            <section className="space-y-4 rounded-2xl border border-slate-800/90 bg-[#141c2f] p-6">
              <h2 className="text-base font-semibold text-white">Adult Content Policy</h2>
              <label className="flex items-start gap-3">
                <input
                  type="checkbox"
                  checked={allowAdultContent}
                  onChange={(event) => setAllowAdultContent(event.target.checked)}
                  className="mt-0.5 h-4 w-4 accent-rose-500"
                />
                <span className="text-sm text-slate-200">
                  <span className="font-medium">Allow Adult Content (18+)</span>
                  <span className="mt-0.5 block text-xs text-slate-400">
                    Disabled (SFW) by default. Even when enabled globally, each user must also have
                    the per-user <code className="rounded bg-slate-800 px-1">allowAdult</code>{' '}
                    permission enabled.
                  </span>
                </span>
              </label>
            </section>

            <section className="space-y-4 rounded-2xl border border-slate-800/90 bg-[#141c2f] p-6">
              <h2 className="text-base font-semibold text-white">Enabled Media Domains &amp; Quotas</h2>
              <div className="flex flex-wrap gap-3">
                {MEDIA_DOMAINS.map((domain) => (
                  <label
                    key={domain.value}
                    className="inline-flex items-center gap-2 rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2 text-sm text-slate-200"
                  >
                    <input
                      type="checkbox"
                      checked={enabledDomains.includes(domain.value)}
                      onChange={() => toggleDomain(domain.value)}
                      className="h-4 w-4 accent-indigo-500"
                    />
                    {domain.label}
                  </label>
                ))}
              </div>
              <div className="max-w-xs">
                <label htmlFor="default-quota" className="mb-1 block text-xs font-medium text-slate-300">
                  Default Weekly Request Quota
                </label>
                <input
                  id="default-quota"
                  type="number"
                  min={0}
                  value={defaultQuota}
                  onChange={(event) => setDefaultQuota(Math.max(0, Number(event.target.value) || 0))}
                  className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2 text-sm text-white"
                />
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
                  <label htmlFor="sfw-webhook" className="mb-1 block text-xs font-medium text-slate-300">
                    SFW Notification Webhook URL
                  </label>
                  <input
                    id="sfw-webhook"
                    type="password"
                    autoComplete="off"
                    value={sfwWebhookUrl}
                    onChange={(event) => setSfwWebhookUrl(event.target.value)}
                    placeholder={
                      settingsQuery.data?.sfwWebhookUrlSet
                        ? 'Stored — leave blank to keep'
                        : 'https://hooks.example.com/sfw'
                    }
                    className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2 text-sm text-white placeholder-slate-500"
                  />
                </div>

                <div>
                  <label htmlFor="adult-webhook" className="mb-1 block text-xs font-medium text-slate-300">
                    Adult (18+) Notification Webhook URL
                  </label>
                  <input
                    id="adult-webhook"
                    type="password"
                    autoComplete="off"
                    value={adultWebhookUrl}
                    onChange={(event) => setAdultWebhookUrl(event.target.value)}
                    placeholder={
                      settingsQuery.data?.adultWebhookUrlSet
                        ? 'Stored — leave blank to keep'
                        : 'https://hooks.example.com/adult'
                    }
                    className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2 text-sm text-white placeholder-slate-500"
                  />
                </div>

                <div className="md:col-span-2">
                  <label htmlFor="webhook-secret" className="mb-1 block text-xs font-medium text-slate-300">
                    Outbound Webhook Signing Secret
                  </label>
                  <input
                    id="webhook-secret"
                    type="password"
                    autoComplete="off"
                    value={webhookSecret}
                    onChange={(event) => setWebhookSecret(event.target.value)}
                    placeholder={
                      settingsQuery.data?.webhookSecretSet
                        ? 'Stored — leave blank to keep'
                        : 'Optional HMAC-SHA256 secret'
                    }
                    className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2 text-sm text-white placeholder-slate-500"
                  />
                </div>
              </div>
            </section>

            <div className="flex justify-end">
              <button
                type="submit"
                disabled={saveSettingsMutation.isPending}
                className="inline-flex items-center gap-2 rounded-xl bg-indigo-600 px-5 py-2.5 text-sm font-semibold text-white hover:bg-indigo-500 disabled:opacity-60"
              >
                {saveSettingsMutation.isPending ? (
                  <Loader2 className="h-4 w-4 animate-spin" />
                ) : (
                  <Save className="h-4 w-4" />
                )}
                Save Settings
              </button>
            </div>
          </form>
        )
      ) : tab === 'instances' ? (
        <InstancesSection />
      ) : (
        <UsersSection />
      )}
    </div>
  );
}
