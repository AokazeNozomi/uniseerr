import type { FormEvent, ReactNode } from 'react';
import { BookText, FolderOpen, RefreshCw, Save } from 'lucide-react';
import type { ArrIntegrationSummary } from './api';
import { Badge, ErrorBanner, NoticeBanner } from './ui';

export interface ArrSettingsPathItem {
  id: string;
  label: string;
  envVar: string;
  path: string;
}

export interface ArrSettingsShellProps {
  description?: string;
  docsUrl?: string;
  integrations: ArrIntegrationSummary[];
  paths: ArrSettingsPathItem[];
  loading: boolean;
  saving: boolean;
  hasData: boolean;
  isDirty?: boolean;
  error: string | null;
  notice: string | null;
  onRefresh: () => void;
  onSubmit: (event: FormEvent<HTMLFormElement>) => void;
  preferencesTitle: string;
  preferencesDescription?: string;
  children: ReactNode;
}

type HealthTone = 'emerald' | 'amber' | 'rose' | 'neutral';

const HEALTH_DOT_CLASSES: Record<HealthTone, string> = {
  emerald: 'bg-emerald-400',
  amber: 'bg-amber-400',
  rose: 'bg-rose-400',
  neutral: 'bg-slate-500',
};

function resolveIntegrationHealth(integration: ArrIntegrationSummary): {
  tone: HealthTone;
  label: string;
} {
  const statusText = integration.status?.trim() ?? '';
  const lower = statusText.toLowerCase();
  if (
    lower.includes('error') ||
    lower.includes('fail') ||
    lower.includes('down') ||
    lower.includes('unhealthy')
  ) {
    return { tone: 'rose', label: statusText || 'Error' };
  }
  if (integration.configured && integration.enabled) {
    return { tone: 'emerald', label: statusText || 'Connected' };
  }
  if (integration.configured) {
    return { tone: 'amber', label: statusText || 'Missing Secret' };
  }
  return { tone: 'neutral', label: statusText || 'Not Configured' };
}

export function ArrSettingsShell({
  docsUrl,
  integrations,
  paths,
  loading,
  saving,
  hasData,
  isDirty = false,
  error,
  notice,
  onRefresh,
  onSubmit,
  preferencesTitle,
  children,
}: ArrSettingsShellProps) {
  const hasStatusRows = integrations.length > 0 || paths.length > 0;

  return (
    <div className="space-y-5">
      <div className="flex items-center justify-between gap-3">
        <h1 className="text-2xl font-semibold tracking-tight text-white">Settings</h1>
        <div className="flex flex-wrap gap-2">
          {docsUrl ? (
            <a
              href={docsUrl}
              target="_blank"
              rel="noreferrer"
              className="inline-flex items-center gap-1.5 rounded-lg border border-[#232B40] bg-[#111520] px-3 py-2 text-xs font-medium text-slate-200 transition hover:bg-[#192033]"
            >
              <BookText className="h-3.5 w-3.5" />
              Documentation
            </a>
          ) : null}
          <button
            type="button"
            onClick={onRefresh}
            disabled={loading || saving}
            className="inline-flex items-center gap-1.5 rounded-lg border border-[#232B40] bg-[#111520] px-3 py-2 text-xs font-medium text-slate-200 transition hover:bg-[#192033] disabled:opacity-50"
          >
            <RefreshCw className={`h-3.5 w-3.5 ${loading ? 'animate-spin' : ''}`} />
            Refresh
          </button>
        </div>
      </div>

      {error ? <ErrorBanner message={error} /> : null}
      {notice ? <NoticeBanner message={notice} /> : null}

      {loading && !hasData ? (
        <div className="rounded-xl border border-[#1F2638] bg-[#111520] p-10 text-center text-sm text-slate-400">
          Loading settings…
        </div>
      ) : hasData ? (
        <>
          <section className="overflow-hidden rounded-xl border border-[#1F2638] bg-[#111520]">
            <div className="border-b border-[#1F2638] px-4 py-3">
              <h2 className="text-sm font-semibold text-white">Integrations & Paths</h2>
            </div>

            {!hasStatusRows ? (
              <p className="px-4 py-6 text-center text-xs text-slate-500">
                No integration or path entries reported.
              </p>
            ) : (
              <div className="overflow-x-auto">
                <table className="w-full text-left text-sm">
                  <thead className="border-b border-[#1F2638] text-[11px] uppercase tracking-wide text-slate-500">
                    <tr>
                      <th className="px-4 py-2 font-medium">Name</th>
                      <th className="px-4 py-2 font-medium">Status</th>
                      <th className="px-4 py-2 font-medium">Env Var</th>
                      <th className="px-4 py-2 font-medium">Endpoint / Path</th>
                    </tr>
                  </thead>
                  <tbody className="divide-y divide-[#1A2030]">
                    {integrations.map((integration) => {
                      const health = resolveIntegrationHealth(integration);
                      return (
                        <tr key={`int-${integration.id}`} className="hover:bg-[#151B2A]">
                          <td className="px-4 py-2.5 font-medium text-slate-100">
                            {integration.name}
                          </td>
                          <td className="px-4 py-2.5">
                            <span className="inline-flex items-center gap-2 text-xs text-slate-200">
                              <span
                                aria-hidden="true"
                                className={`h-2 w-2 rounded-full ${HEALTH_DOT_CLASSES[health.tone]}`}
                              />
                              <span>{health.label}</span>
                            </span>
                          </td>
                          <td className="px-4 py-2.5 font-mono text-xs text-slate-400">
                            {integration.envVar ?? '—'}
                          </td>
                          <td className="max-w-md truncate px-4 py-2.5 font-mono text-xs text-slate-400">
                            {health.tone !== 'emerald' && integration.note
                              ? integration.endpoint
                                ? `${integration.endpoint} — ${integration.note}`
                                : integration.note
                              : (integration.endpoint ?? integration.note ?? '—')}
                          </td>
                        </tr>
                      );
                    })}
                    {paths.map((item) => (
                      <tr key={`path-${item.id}`} className="hover:bg-[#151B2A]">
                        <td className="px-4 py-2.5 font-medium text-slate-100">
                          <span className="inline-flex items-center gap-1.5">
                            <FolderOpen className="h-3.5 w-3.5 text-slate-500" />
                            {item.label}
                          </span>
                        </td>
                        <td className="px-4 py-2.5">
                          <span className="inline-flex items-center gap-2 text-xs text-slate-300">
                            <span
                              aria-hidden="true"
                              className={`h-2 w-2 rounded-full ${HEALTH_DOT_CLASSES.neutral}`}
                            />
                            Read-only
                          </span>
                        </td>
                        <td className="px-4 py-2.5 font-mono text-xs text-slate-400">
                          {item.envVar}
                        </td>
                        <td className="max-w-md truncate px-4 py-2.5 font-mono text-xs text-slate-400">
                          {item.path}
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            )}
          </section>

          <form
            onSubmit={onSubmit}
            className="space-y-5 rounded-xl border border-[#1F2638] bg-[#111520] p-5"
          >
            <div className="flex items-center justify-between gap-3">
              <h2 className="text-sm font-semibold text-white">{preferencesTitle}</h2>
              {isDirty ? <Badge tone="amber">Unsaved changes</Badge> : null}
            </div>

            {children}

            <div className="flex items-center justify-end gap-3 border-t border-[#1F2638] pt-4">
              {isDirty ? (
                <span className="text-xs text-amber-300">You have unsaved changes.</span>
              ) : null}
              <button
                type="submit"
                disabled={saving}
                className="inline-flex items-center gap-1.5 rounded-lg bg-[var(--arr-accent-btn-bg)] px-4 py-2 text-sm font-semibold text-[var(--arr-accent-btn-fg)] transition hover:bg-[var(--arr-accent-btn-hover)] disabled:opacity-50"
              >
                <Save className="h-4 w-4" />
                {saving ? 'Saving…' : 'Save Settings'}
              </button>
            </div>
          </form>
        </>
      ) : null}
    </div>
  );
}
