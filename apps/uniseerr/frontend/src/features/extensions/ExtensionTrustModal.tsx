import { Check, CheckCircle2, Copy, Download, Loader2, ShieldAlert } from 'lucide-react';
import { useEffect, useState } from 'react';
import type { AvailableRepoEntry, InstalledExtension } from '../../core/api/types';
import { Badge, type BadgeTone } from '../../core/ui/Badge';
import { ModalDialog } from '../../core/ui/ModalDialog';
import { useToast } from '../../core/ui/ToastProvider';

export type TrustInspectionTarget =
  | { kind: 'installed'; extension: InstalledExtension }
  | { kind: 'available'; entry: AvailableRepoEntry };

function formatVersion(version: string): string {
  const trimmed = version.trim();
  if (!trimmed) {
    return '—';
  }
  return trimmed.startsWith('v') || trimmed.startsWith('V') ? trimmed : `v${trimmed}`;
}

function statusBadge(extension: InstalledExtension): { label: string; tone: BadgeTone } {
  if (extension.status === 'approved' && extension.enabled) {
    return { label: 'Approved', tone: 'emerald' };
  }
  if (extension.status === 'pending_approval') {
    return { label: 'Pending Approval', tone: 'amber' };
  }
  return { label: 'Disabled', tone: 'neutral' };
}

function ratingBadgeTone(rating: string): BadgeTone {
  switch (rating) {
    case 'safe':
      return 'sky';
    case 'adult':
      return 'rose';
    default:
      return 'amber';
  }
}

export function ExtensionTrustModal({
  target,
  busy = false,
  error = null,
  onApprove,
  onReject,
  onInstall,
  onClose,
}: {
  target: TrustInspectionTarget | null;
  busy?: boolean;
  error?: string | null;
  onApprove: (extension: InstalledExtension) => void;
  onReject: (extension: InstalledExtension) => void;
  onInstall: (entry: AvailableRepoEntry) => void;
  onClose: () => void;
}) {
  const { pushToast } = useToast();
  const [copiedHash, setCopiedHash] = useState<string | null>(null);

  const sha256 =
    target?.kind === 'installed'
      ? target.extension.expectedSha256.trim()
      : target?.kind === 'available'
        ? target.entry.sha256.trim()
        : '';

  const targetId = target?.kind === 'installed' ? target.extension.id : target?.entry.id ?? '';

  useEffect(() => {
    setCopiedHash(null);
  }, [sha256, targetId]);

  if (!target) {
    return null;
  }

  const isInstalled = target.kind === 'installed';
  const name = isInstalled ? target.extension.name : target.entry.name;
  const version = isInstalled ? target.extension.version : target.entry.version;
  const description = isInstalled ? target.extension.description : target.entry.description;
  const contentRating = isInstalled ? target.extension.contentRating : target.entry.contentRating;
  const languages = isInstalled ? target.extension.languages : target.entry.languages;
  const media = isInstalled ? target.extension.media : target.entry.media;
  const hosts = isInstalled ? target.extension.hosts : target.entry.hosts;
  const covers = isInstalled ? target.extension.covers : target.entry.covers;
  const approvedSha256 = isInstalled ? target.extension.approvedSha256?.trim() ?? '' : '';
  const digestChanged = Boolean(
    isInstalled && approvedSha256 && sha256 && approvedSha256 !== sha256,
  );
  const status = isInstalled ? statusBadge(target.extension) : null;
  const isCopied = Boolean(sha256 && copiedHash === sha256);

  async function handleCopySha() {
    if (!sha256) {
      return;
    }
    try {
      await navigator.clipboard.writeText(sha256);
      setCopiedHash(sha256);
      pushToast('SHA-256 digest copied.', 'success');
    } catch {
      pushToast('Unable to copy SHA-256 digest.', 'error');
    }
  }

  return (
    <ModalDialog
      open={Boolean(target)}
      title={name}
      subtitle={`${formatVersion(version)}${isInstalled && target.extension.isBuiltin ? ' · Built-in' : ''}`}
      onClose={onClose}
      dismissible={!busy}
      maxWidthClass="max-w-xl"
    >
      <div className="space-y-4">
        {error ? (
          <div
            role="alert"
            className="flex items-start gap-2 rounded-xl border border-rose-500/40 bg-rose-950/40 p-3 text-xs text-rose-200"
          >
            <ShieldAlert className="mt-0.5 h-4 w-4 shrink-0 text-rose-300" aria-hidden="true" />
            <span>{error}</span>
          </div>
        ) : null}

        <div className="flex flex-wrap items-center gap-2">
          {status ? <Badge tone={status.tone}>{status.label}</Badge> : null}
          <Badge tone={ratingBadgeTone(contentRating)}>{contentRating}</Badge>
          {media.map((entry) => (
            <Badge key={entry} tone="neutral">
              {entry}
            </Badge>
          ))}
        </div>

        {description ? (
          <p className="text-sm leading-relaxed text-slate-300">{description}</p>
        ) : null}

        {isInstalled && target.extension.lastError ? (
          <div className="rounded-xl border border-amber-500/35 bg-amber-950/30 p-3 text-xs text-amber-100">
            <p className="font-semibold">Last error</p>
            <p className="mt-1 break-words text-amber-200/90">{target.extension.lastError}</p>
          </div>
        ) : null}

        {digestChanged ? (
          <div className="rounded-xl border border-rose-500/40 bg-rose-950/35 p-3 text-xs text-rose-100">
            <p className="font-semibold">SHA-256 digest changed</p>
            <p className="mt-1 text-rose-200/90">
              This script differs from the previously approved digest. Verify the checksum before
              approving.
            </p>
          </div>
        ) : null}

        <div className="space-y-4 rounded-2xl border border-slate-800 bg-[#0b0f19] p-4 text-xs">
          <div>
            <div className="flex items-center justify-between gap-2">
              <span className="font-semibold text-slate-300">SHA-256 Digest</span>
              {sha256 ? (
                <button
                  type="button"
                  onClick={() => void handleCopySha()}
                  className="inline-flex items-center gap-1 rounded-lg border border-slate-700 bg-[#141c2f] px-2.5 py-1 text-[11px] font-medium text-slate-200 transition hover:border-sky-400/50 hover:text-sky-200"
                >
                  {isCopied ? (
                    <>
                      <Check className="h-3 w-3 text-emerald-400" aria-hidden="true" />
                      Copied
                    </>
                  ) : (
                    <>
                      <Copy className="h-3 w-3" aria-hidden="true" />
                      Copy
                    </>
                  )}
                </button>
              ) : null}
            </div>
            <code className="mt-1.5 block break-all rounded-lg bg-[#141c2f] p-2.5 font-mono text-[11px] text-sky-300">
              {sha256 || 'No digest provided'}
            </code>
          </div>

          {digestChanged ? (
            <div>
              <span className="font-semibold text-slate-400">Previously Approved Digest</span>
              <code className="mt-1.5 block break-all rounded-lg bg-[#141c2f] p-2.5 font-mono text-[11px] text-slate-400">
                {approvedSha256}
              </code>
            </div>
          ) : null}

          <div>
            <span className="font-semibold text-slate-300">Allowed API Hosts</span>
            {hosts.length === 0 ? (
              <p className="mt-1 text-slate-500">None declared.</p>
            ) : (
              <ul className="mt-1.5 flex flex-wrap gap-1.5">
                {hosts.map((host) => (
                  <li
                    key={host}
                    className="rounded-lg border border-slate-700/80 bg-[#141c2f] px-2 py-0.5 font-mono text-[11px] text-slate-200"
                  >
                    {host}
                  </li>
                ))}
              </ul>
            )}
          </div>

          <div>
            <span className="font-semibold text-slate-300">Allowed Cover Hosts</span>
            {covers.length === 0 ? (
              <p className="mt-1 text-slate-500">None declared.</p>
            ) : (
              <ul className="mt-1.5 flex flex-wrap gap-1.5">
                {covers.map((host) => (
                  <li
                    key={host}
                    className="rounded-lg border border-slate-700/80 bg-[#141c2f] px-2 py-0.5 font-mono text-[11px] text-slate-200"
                  >
                    {host}
                  </li>
                ))}
              </ul>
            )}
          </div>

          {languages.length > 0 ? (
            <div>
              <span className="font-semibold text-slate-300">Languages</span>
              <p className="mt-1 font-mono text-slate-200">{languages.join(', ')}</p>
            </div>
          ) : null}
        </div>

        <div className="flex flex-wrap justify-end gap-2.5 border-t border-slate-800 pt-4">
          <button
            type="button"
            disabled={busy}
            onClick={onClose}
            className="rounded-xl border border-slate-700 px-4 py-2 text-sm font-medium text-slate-300 transition hover:bg-slate-800 hover:text-white disabled:opacity-50"
          >
            Close
          </button>

          {isInstalled ? (
            <>
              {target.extension.status === 'pending_approval' ? (
                <button
                  type="button"
                  disabled={busy}
                  onClick={() => onReject(target.extension)}
                  className="rounded-xl border border-rose-500/40 bg-rose-500/10 px-4 py-2 text-sm font-medium text-rose-200 transition hover:bg-rose-500/20 disabled:opacity-50"
                >
                  Reject &amp; Remove
                </button>
              ) : target.extension.enabled ? (
                <button
                  type="button"
                  disabled={busy}
                  onClick={() => onReject(target.extension)}
                  className="rounded-xl border border-rose-500/40 bg-rose-500/10 px-4 py-2 text-sm font-medium text-rose-200 transition hover:bg-rose-500/20 disabled:opacity-50"
                >
                  Disable
                </button>
              ) : null}
              {target.extension.status !== 'approved' || !target.extension.enabled ? (
                <button
                  type="button"
                  disabled={busy || !sha256}
                  onClick={() => onApprove(target.extension)}
                  className="inline-flex items-center gap-1.5 rounded-xl bg-emerald-600 px-4 py-2 text-sm font-semibold text-white transition hover:bg-emerald-500 disabled:opacity-50"
                >
                  {busy ? (
                    <Loader2 className="h-4 w-4 animate-spin" aria-hidden="true" />
                  ) : (
                    <CheckCircle2 className="h-4 w-4" aria-hidden="true" />
                  )}
                  Approve
                </button>
              ) : null}
            </>
          ) : (
            <button
              type="button"
              disabled={busy}
              onClick={() => onInstall(target.entry)}
              className="inline-flex items-center gap-1.5 rounded-xl bg-sky-600 px-4 py-2 text-sm font-semibold text-white transition hover:bg-sky-500 disabled:opacity-50"
            >
              {busy ? (
                <Loader2 className="h-4 w-4 animate-spin" aria-hidden="true" />
              ) : (
                <Download className="h-4 w-4" aria-hidden="true" />
              )}
              Install
            </button>
          )}
        </div>
      </div>
    </ModalDialog>
  );
}
