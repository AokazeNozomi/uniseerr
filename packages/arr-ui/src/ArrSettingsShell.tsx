import type { FormEvent, ReactNode } from 'react';
import { BookText, ExternalLink, FolderOpen, RefreshCw, Save } from 'lucide-react';
import type { ArrIntegrationSummary } from './api';
import { Badge, ErrorBanner, NoticeBanner } from './ui';

export interface ArrSettingsPathItem {
  id: string;
  label: string;
  envVar: string;
  path: string;
}

export interface ArrSettingsShellProps {
  description: string;
  docsUrl: string;
  apiDocsUrl?: string;
  integrations: ArrIntegrationSummary[];
  paths: ArrSettingsPathItem[];
  loading: boolean;
  saving: boolean;
  hasData: boolean;
  error: string | null;
  notice: string | null;
  onRefresh: () => void;
  onSubmit: (event: FormEvent<HTMLFormElement>) => void;
  preferencesTitle: string;
  preferencesDescription: string;
  children: ReactNode;
}

export function ArrSettingsShell({
  description,
  docsUrl,
  apiDocsUrl = '/api-docs',
  integrations,
  paths,
  loading,
  saving,
  hasData,
  error,
  notice,
  onRefresh,
  onSubmit,
  preferencesTitle,
  preferencesDescription,
  children,
}: ArrSettingsShellProps) {
  return (
    <div className="space-y-6">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-end sm:justify-between">
        <div>
          <h1 className="text-2xl font-semibold tracking-tight text-white">Settings</h1>
          <p className="mt-1 text-sm text-slate-400">{description}</p>
        </div>
        <div className="flex flex-wrap gap-2">
          <a
            href={apiDocsUrl}
            target="_blank"
            rel="noreferrer"
            className="inline-flex items-center gap-1.5 rounded-lg border border-[#232B40] bg-[#111520] px-3 py-2 text-xs font-medium text-indigo-300 transition hover:bg-[#192033]"
          >
            API Docs ({apiDocsUrl})
            <ExternalLink className="h-3.5 w-3.5" />
          </a>
          <a
            href={docsUrl}
            target="_blank"
            rel="noreferrer"
            className="inline-flex items-center gap-1.5 rounded-lg border border-[#232B40] bg-[#111520] px-3 py-2 text-xs font-medium text-slate-200 transition hover:bg-[#192033]"
          >
            <BookText className="h-3.5 w-3.5" />
            Documentation
          </a>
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
          <section className="rounded-xl border border-[#1F2638] bg-[#111520] p-5">
            <div className="mb-4">
              <h2 className="text-base font-semibold text-white">Integration Status</h2>
              <p className="mt-0.5 text-xs text-slate-400">
                Read-only view of environment-configured service endpoints.
              </p>
            </div>

            {integrations.length === 0 ? (
              <p className="text-xs text-slate-500">No integration status entries reported.</p>
            ) : (
              <div className="grid grid-cols-1 gap-3 sm:grid-cols-2 lg:grid-cols-3">
                {integrations.map((integration) => (
                  <div
                    key={integration.id}
                    className="rounded-lg border border-[#1F2638] bg-[#0B0D14] p-3.5"
                  >
                    <div className="flex items-center justify-between gap-2">
                      <span className="text-sm font-medium text-white">{integration.name}</span>
                      <Badge
                        tone={
                          integration.configured && integration.enabled
                            ? 'emerald'
                            : integration.configured
                              ? 'amber'
                              : 'neutral'
                        }
                      >
                        {integration.status ??
                          (integration.configured
                            ? integration.enabled
                              ? 'Connected'
                              : 'Missing Secret'
                            : 'Not Configured')}
                      </Badge>
                    </div>
                    {integration.envVar ? (
                      <p className="mt-1.5 font-mono text-[10px] uppercase tracking-wide text-indigo-300/80">
                        {integration.envVar}
                      </p>
                    ) : null}
                    {integration.endpoint ? (
                      <p className="mt-1 truncate font-mono text-[11px] text-slate-400">
                        {integration.endpoint}
                      </p>
                    ) : null}
                    {integration.note ? (
                      <p className="mt-1 text-[11px] text-slate-500">{integration.note}</p>
                    ) : null}
                  </div>
                ))}
              </div>
            )}

            {paths.length > 0 ? (
              <div className="mt-4 grid grid-cols-1 gap-3 border-t border-[#1F2638] pt-4 sm:grid-cols-2">
                {paths.map((item) => (
                  <div
                    key={item.id}
                    className="rounded-lg border border-[#1F2638] bg-[#0B0D14] p-3.5"
                  >
                    <div className="flex items-center justify-between gap-2">
                      <span className="inline-flex items-center gap-1.5 text-sm font-medium text-white">
                        <FolderOpen className="h-4 w-4 text-slate-400" />
                        {item.label}
                      </span>
                      <Badge>Read-only</Badge>
                    </div>
                    <p className="mt-1.5 font-mono text-[10px] uppercase tracking-wide text-indigo-300/80">
                      {item.envVar}
                    </p>
                    <p className="mt-1 truncate font-mono text-[11px] text-slate-400">
                      {item.path}
                    </p>
                  </div>
                ))}
              </div>
            ) : null}
          </section>

          <form
            onSubmit={onSubmit}
            className="space-y-6 rounded-xl border border-[#1F2638] bg-[#111520] p-5"
          >
            <div>
              <h2 className="text-base font-semibold text-white">{preferencesTitle}</h2>
              <p className="mt-0.5 text-xs text-slate-400">{preferencesDescription}</p>
            </div>

            {children}

            <div className="flex justify-end border-t border-[#1F2638] pt-4">
              <button
                type="submit"
                disabled={saving}
                className="inline-flex items-center gap-1.5 rounded-lg bg-indigo-600 px-4 py-2 text-sm font-semibold text-white transition hover:bg-indigo-500 disabled:opacity-50"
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
