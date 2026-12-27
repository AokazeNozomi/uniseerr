import { AlertTriangle, CheckCircle2, Pencil, PlugZap, Trash2, XCircle } from 'lucide-react';
import type { ServiceInstance } from '../../core/api/types';
import { Badge } from '../../core/ui/Badge';

export function formatInstanceTestMessage(
  instance: ServiceInstance,
  ok: boolean,
  message: string,
): string {
  if (!ok || instance.kind !== 'scryer') return message;
  return instance.apiKeySet
    ? 'Scryer health check passed. API key not verified.'
    : 'Scryer health check passed. API key missing.';
}

export function InstanceCard({
  instance,
  testing,
  deleting,
  onTest,
  onEdit,
  onFocusApiKey,
  onDelete,
}: {
  instance: ServiceInstance;
  testing: boolean;
  deleting: boolean;
  onTest: () => void;
  onEdit: () => void;
  onFocusApiKey: () => void;
  onDelete: () => void;
}) {
  return (
    <div className="flex flex-col gap-3 rounded-2xl border border-slate-800/90 bg-[#141c2f] p-4 sm:flex-row sm:items-center sm:justify-between">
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
                onClick={onFocusApiKey}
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
            {formatInstanceTestMessage(
              instance,
              instance.lastTestStatus === 'ok',
              instance.lastTestMessage ?? instance.lastTestStatus,
            )}
          </p>
        ) : null}
      </div>

      <div className="flex flex-wrap items-center gap-2">
        <button
          type="button"
          disabled={testing}
          onClick={onTest}
          className="inline-flex items-center gap-1.5 rounded-xl border border-slate-700 bg-slate-900/70 px-3 py-1.5 text-xs font-medium text-slate-200 hover:bg-slate-800 disabled:opacity-50"
        >
          <PlugZap className="h-3.5 w-3.5 text-indigo-300" />
          Test Connection
        </button>
        <button
          type="button"
          disabled={deleting}
          onClick={onEdit}
          aria-label={`Edit ${instance.name}`}
          className="rounded-xl border border-slate-700 p-1.5 text-slate-300 hover:bg-slate-800 disabled:opacity-50"
        >
          <Pencil className="h-4 w-4" />
        </button>
        <button
          type="button"
          disabled={deleting}
          onClick={onDelete}
          aria-label={`Delete ${instance.name}`}
          className="rounded-xl border border-slate-700 p-1.5 text-slate-400 hover:border-rose-500/50 hover:text-rose-300 disabled:cursor-not-allowed disabled:opacity-40"
        >
          <Trash2 className="h-4 w-4" />
        </button>
      </div>
    </div>
  );
}
