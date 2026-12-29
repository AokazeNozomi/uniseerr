import {
  Ban,
  ChevronDown,
  ChevronUp,
  ExternalLink,
  Flag,
  Languages,
  Loader2,
  MessageSquarePlus,
  Send,
  ShieldCheck,
  SlidersHorizontal,
} from 'lucide-react';
import type { MediaServerLink } from '../../core/api/types';

export function MediaActionBar({
  primaryServerLinks,
  isAvailable,
  canRequestTranslation,
  canRequest,
  has4k,
  isAdmin,
  isBlocklisted,
  requestDisabled,
  requestPending,
  translationPending,
  blocklistPending,
  needsTranslation,
  advancedOpen,
  noteExpanded,
  onRequestTranslation,
  onOpenReportIssue,
  onRequest,
  onToggleNeedsTranslation,
  onToggleAdvanced,
  onToggleNote,
  onToggleBlocklist,
}: {
  primaryServerLinks: Array<MediaServerLink & { safeUrl: string }>;
  isAvailable: boolean;
  canRequestTranslation: boolean;
  canRequest: boolean;
  has4k: boolean;
  isAdmin: boolean;
  isBlocklisted: boolean;
  requestDisabled: boolean;
  requestPending: boolean;
  translationPending: boolean;
  blocklistPending: boolean;
  needsTranslation: boolean;
  advancedOpen: boolean;
  noteExpanded: boolean;
  onRequestTranslation: () => void;
  onOpenReportIssue: () => void;
  onRequest: (is4k: boolean) => void;
  onToggleNeedsTranslation: (checked: boolean) => void;
  onToggleAdvanced: () => void;
  onToggleNote: () => void;
  onToggleBlocklist: () => void;
}) {
  return (
    <div className="flex flex-wrap items-center gap-3">
      {primaryServerLinks.map((link, index) => (
        <a
          key={`${link.service}-${link.safeUrl}`}
          href={link.safeUrl}
          target="_blank"
          rel="noreferrer noopener"
          className={`inline-flex items-center gap-2 rounded-xl px-5 py-2.5 text-sm font-semibold transition ${
            index === 0 && isAvailable
              ? 'bg-emerald-600 text-white shadow-lg shadow-emerald-950/50 hover:bg-emerald-500'
              : 'border border-emerald-500/40 bg-emerald-500/15 text-emerald-200 hover:bg-emerald-500/25'
          }`}
        >
          <ExternalLink className="h-4 w-4" aria-hidden="true" />
          {link.label}
        </a>
      ))}

      {canRequestTranslation ? (
        <button
          type="button"
          disabled={translationPending}
          onClick={onRequestTranslation}
          className="inline-flex items-center gap-2 rounded-xl border border-amber-500/40 bg-amber-500/15 px-4 py-2.5 text-sm font-semibold text-amber-100 transition hover:bg-amber-500/25 disabled:opacity-60"
        >
          {translationPending ? (
            <Loader2 className="h-4 w-4 animate-spin" aria-hidden="true" />
          ) : (
            <Languages className="h-4 w-4" aria-hidden="true" />
          )}
          Request Translation (KeigoSub)
        </button>
      ) : null}

      {canRequestTranslation ? (
        <button
          type="button"
          onClick={onOpenReportIssue}
          className="inline-flex items-center gap-2 rounded-xl border border-rose-500/40 bg-rose-500/15 px-4 py-2.5 text-sm font-semibold text-rose-100 transition hover:bg-rose-500/25"
        >
          <Flag className="h-4 w-4" aria-hidden="true" />
          Report Issue
        </button>
      ) : null}

      {canRequest ? (
        <button
          type="button"
          disabled={requestDisabled}
          onClick={() => onRequest(false)}
          className="inline-flex items-center gap-2 rounded-xl bg-sky-600 px-5 py-2.5 text-sm font-semibold text-white shadow-lg shadow-sky-950/50 transition hover:bg-sky-500 disabled:opacity-60"
        >
          {requestPending ? (
            <Loader2 className="h-4 w-4 animate-spin" aria-hidden="true" />
          ) : (
            <Send className="h-4 w-4" aria-hidden="true" />
          )}
          Request
        </button>
      ) : null}

      {canRequest && has4k ? (
        <button
          type="button"
          disabled={requestDisabled}
          onClick={() => onRequest(true)}
          className="inline-flex items-center gap-2 rounded-xl border border-sky-400/50 bg-sky-500/15 px-4 py-2.5 text-sm font-semibold text-sky-100 transition hover:bg-sky-500/25 disabled:opacity-60"
        >
          <Send className="h-4 w-4" aria-hidden="true" />
          Request 4K
        </button>
      ) : null}

      {canRequest ? (
        <label className="inline-flex cursor-pointer items-center gap-2 rounded-xl border border-slate-700/80 bg-[#141c2f]/80 px-3.5 py-2.5 text-sm font-medium text-slate-200 transition hover:border-slate-600">
          <input
            type="checkbox"
            checked={needsTranslation}
            onChange={(event) => onToggleNeedsTranslation(event.target.checked)}
            className="h-4 w-4 rounded border-slate-600 bg-[#0b0f19] accent-sky-500"
          />
          Needs translation (KeigoSub)
        </label>
      ) : null}

      {isAdmin && canRequest ? (
        <button
          type="button"
          aria-expanded={advancedOpen}
          onClick={onToggleAdvanced}
          className="inline-flex items-center gap-1.5 rounded-xl border border-slate-700/80 bg-[#141c2f]/80 px-3.5 py-2.5 text-sm font-medium text-slate-300 transition hover:border-slate-600 hover:text-white"
        >
          <SlidersHorizontal className="h-4 w-4" aria-hidden="true" />
          Advanced Options
          {advancedOpen ? (
            <ChevronUp className="h-3.5 w-3.5" aria-hidden="true" />
          ) : (
            <ChevronDown className="h-3.5 w-3.5" aria-hidden="true" />
          )}
        </button>
      ) : null}

      {!isAdmin && canRequest ? (
        <button
          type="button"
          aria-expanded={noteExpanded}
          onClick={onToggleNote}
          className="inline-flex items-center gap-1.5 rounded-xl border border-slate-700/80 bg-[#141c2f]/80 px-3.5 py-2.5 text-sm font-medium text-slate-300 transition hover:border-slate-600 hover:text-white"
        >
          <MessageSquarePlus className="h-4 w-4" aria-hidden="true" />
          {noteExpanded ? 'Hide note' : 'Add note'}
        </button>
      ) : null}

      {isAdmin ? (
        <button
          type="button"
          disabled={blocklistPending}
          onClick={onToggleBlocklist}
          className={`inline-flex items-center gap-1.5 rounded-xl border px-3.5 py-2.5 text-sm font-medium transition disabled:opacity-60 ${
            isBlocklisted
              ? 'border-emerald-500/40 bg-emerald-500/15 text-emerald-100 hover:bg-emerald-500/25'
              : 'border-rose-500/40 bg-rose-500/15 text-rose-100 hover:bg-rose-500/25'
          }`}
        >
          {blocklistPending ? (
            <Loader2 className="h-4 w-4 animate-spin" aria-hidden="true" />
          ) : isBlocklisted ? (
            <ShieldCheck className="h-4 w-4" aria-hidden="true" />
          ) : (
            <Ban className="h-4 w-4" aria-hidden="true" />
          )}
          {isBlocklisted ? 'Unblock' : 'Blocklist'}
        </button>
      ) : null}
    </div>
  );
}
