import { useEffect, useState } from 'react';
import { Check, CheckCircle2, Copy } from 'lucide-react';
import type { ArrExtensionBundle } from './api';
import { normalizeVersion } from './http';
import { useToast } from './Toast';
import { ErrorBanner, Modal } from './ui';

export interface ExtensionTrustModalProps {
  bundle: ArrExtensionBundle;
  trustGateName: string;
  statusLabel: string;
  hasEcosystems: boolean;
  busy: boolean;
  error?: string | null;
  onApprove: (bundle: ArrExtensionBundle) => void;
  onDisable: (bundle: ArrExtensionBundle) => void;
  onClose: () => void;
}

export function ExtensionTrustModal({
  bundle,
  trustGateName,
  statusLabel,
  hasEcosystems,
  busy,
  error,
  onApprove,
  onDisable,
  onClose,
}: ExtensionTrustModalProps) {
  const toast = useToast();
  const [copiedSha, setCopiedSha] = useState<string | null>(null);
  const sha = bundle.sha256.trim();
  const isCopied = Boolean(sha && copiedSha === sha);

  useEffect(() => {
    setCopiedSha(null);
  }, [bundle.sha256, bundle.id]);

  async function handleCopySha() {
    if (!sha) return;
    try {
      await navigator.clipboard.writeText(sha);
      setCopiedSha(sha);
      toast.success('Copied SHA-256 digest.');
    } catch {
      toast.error('Unable to copy SHA-256 digest.');
    }
  }

  return (
    <Modal
      title={`${trustGateName} — ${bundle.name}`}
      subtitle={`Version ${normalizeVersion(bundle.version)} · Status: ${statusLabel}`}
      onClose={onClose}
      dismissible={!busy}
      maxWidthClass="max-w-xl"
    >
      <div className="space-y-4">
        {error ? <ErrorBanner message={error} /> : null}

        {bundle.trustStatus === 'digest_changed' ? (
          <div className="rounded-lg border border-rose-500/40 bg-rose-500/10 p-3 text-xs text-rose-200">
            <p className="font-semibold">Warning: Bundle SHA-256 digest changed</p>
            <p className="mt-1">
              The upstream bundle differs from your previously approved digest. Verify the new
              checksum before approving.
            </p>
          </div>
        ) : null}

        {!bundle.installed || !sha ? (
          <div className="rounded-lg border border-amber-500/40 bg-amber-500/10 p-3 text-xs text-amber-200">
            Install the bundle first so its SHA-256 digest can be verified.
          </div>
        ) : null}

        <div className="space-y-3 rounded-lg border border-[#1F2638] bg-[#0B0D14] p-4 text-xs">
          {(hasEcosystems && bundle.ecosystem) ||
          bundle.contentRating ||
          bundle.apiFamily ||
          (bundle.languages && bundle.languages.length > 0) ? (
            <div className="grid grid-cols-2 gap-3">
              {hasEcosystems && bundle.ecosystem ? (
                <div>
                  <div className="font-medium text-slate-400">Ecosystem</div>
                  <p className="mt-1 font-mono text-[var(--arr-accent-text)]">{bundle.ecosystem}</p>
                </div>
              ) : null}
              {bundle.contentRating ? (
                <div>
                  <div className="font-medium text-slate-400">Content Rating</div>
                  <p className="mt-1 font-mono text-slate-200">{bundle.contentRating}</p>
                </div>
              ) : null}
              {bundle.apiFamily ? (
                <div>
                  <div className="font-medium text-slate-400">API Family</div>
                  <p className="mt-1 font-mono text-slate-200">{bundle.apiFamily}</p>
                </div>
              ) : null}
              {bundle.languages && bundle.languages.length > 0 ? (
                <div className={bundle.languages.length > 6 ? 'col-span-2' : undefined}>
                  <div className="font-medium text-slate-400">Languages</div>
                  <p className="mt-1 break-words font-mono text-slate-200">
                    {bundle.languages.join(', ')}
                  </p>
                </div>
              ) : null}
            </div>
          ) : null}

          <div>
            <div className="flex items-center justify-between gap-2">
              <div className="font-medium text-slate-400">SHA-256 Digest</div>
              {sha ? (
                <button
                  type="button"
                  onClick={() => void handleCopySha()}
                  aria-label="Copy SHA-256 digest"
                  className="inline-flex items-center gap-1 rounded-md border border-[#263049] bg-[#141926] px-2 py-1 text-[11px] font-medium text-slate-200 transition hover:border-[var(--arr-accent-border)] hover:text-[var(--arr-accent-text)]"
                >
                  {isCopied ? (
                    <>
                      <Check className="h-3 w-3 text-emerald-400" />
                      Copied
                    </>
                  ) : (
                    <>
                      <Copy className="h-3 w-3" />
                      Copy SHA
                    </>
                  )}
                </button>
              ) : null}
            </div>
            {sha ? (
              <code className="mt-1.5 block break-all rounded bg-[#141926] p-2 font-mono text-[11px] text-[var(--arr-accent-text)]">
                {sha}
              </code>
            ) : (
              <p className="mt-1.5 rounded bg-[#141926] p-2 text-[11px] text-slate-400">
                Not computed yet — install the bundle first.
              </p>
            )}
          </div>

          {bundle.previousSha256 ? (
            <div>
              <div className="font-medium text-slate-400">Previously Approved Digest</div>
              <code className="mt-1 block break-all rounded bg-[#141926] p-2 font-mono text-[11px] text-slate-400">
                {bundle.previousSha256}
              </code>
            </div>
          ) : null}

          {bundle.allowedHosts !== undefined ? (
            <div>
              <div className="font-medium text-slate-400">Allowed Hosts (egress allowlist)</div>
              {bundle.allowedHosts.length === 0 ? (
                <p className="mt-1 text-slate-500">No external hosts declared.</p>
              ) : (
                <ul className="mt-1 flex flex-wrap gap-1.5">
                  {bundle.allowedHosts.map((host) => (
                    <li
                      key={host}
                      className="rounded border border-[#263049] bg-[#141926] px-2 py-0.5 font-mono text-[11px] text-slate-200"
                    >
                      {host}
                    </li>
                  ))}
                </ul>
              )}
            </div>
          ) : null}

          {bundle.jpProxyPolicy !== undefined ? (
            <div>
              <div className="font-medium text-slate-400">JP Proxy Policy</div>
              <p className="mt-1 font-mono text-slate-200">{bundle.jpProxyPolicy}</p>
            </div>
          ) : null}
        </div>

        <div className="flex justify-end gap-2 border-t border-[#1F2638] pt-4">
          <button
            type="button"
            disabled={busy}
            onClick={() => onDisable(bundle)}
            className="rounded-lg border border-rose-500/40 bg-rose-500/10 px-4 py-2 text-sm font-medium text-rose-200 transition hover:bg-rose-500/20 disabled:opacity-50"
          >
            Disable
          </button>
          <button
            type="button"
            disabled={busy || !bundle.installed || !sha}
            onClick={() => onApprove(bundle)}
            className="inline-flex items-center gap-1.5 rounded-lg bg-emerald-600 px-4 py-2 text-sm font-semibold text-white transition hover:bg-emerald-500 disabled:opacity-50"
          >
            <CheckCircle2 className="h-4 w-4" />
            Approve
          </button>
        </div>
      </div>
    </Modal>
  );
}
