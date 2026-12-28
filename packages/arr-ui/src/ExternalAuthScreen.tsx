import { ShieldAlert } from 'lucide-react';
import type { AccentTheme } from './ui';

export function ExternalAuthScreen({
  appName,
  accent = 'emerald',
  onRetry,
}: {
  appName: string;
  accent?: AccentTheme;
  onRetry: () => void;
}) {
  return (
    <div
      data-accent={accent}
      className="flex min-h-screen items-center justify-center bg-[#0B0D14] px-4 py-12"
    >
      <div className="w-full max-w-md rounded-2xl border border-[#1F2638] bg-[#111520] p-7 shadow-2xl">
        <div className="mb-5 flex items-center gap-3">
          <div className="flex h-11 w-11 items-center justify-center rounded-xl bg-amber-500/15 text-amber-300 ring-1 ring-amber-500/35">
            <ShieldAlert className="h-6 w-6" />
          </div>
          <div>
            <h1 className="text-xl font-semibold text-white">External Authentication Required</h1>
            <p className="text-xs text-slate-400">Managed by your reverse proxy</p>
          </div>
        </div>
        <p className="mb-6 text-sm leading-relaxed text-slate-300">
          {appName} is configured for external authentication. Sign in through your reverse proxy
          and ensure it forwards the{' '}
          <code className="rounded bg-[#0B0D14] px-1.5 py-0.5 text-xs text-[var(--arr-accent-text)]">
            Remote-User
          </code>{' '}
          header from an address listed in{' '}
          <code className="rounded bg-[#0B0D14] px-1.5 py-0.5 text-xs text-[var(--arr-accent-text)]">
            TRUSTED_PROXIES
          </code>
          .
        </p>
        <button
          type="button"
          onClick={onRetry}
          className="w-full rounded-lg bg-[var(--arr-accent-btn-bg)] px-4 py-2.5 text-sm font-semibold text-[var(--arr-accent-btn-fg)] transition hover:bg-[var(--arr-accent-btn-hover)]"
        >
          Retry
        </button>
      </div>
    </div>
  );
}
