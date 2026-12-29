import type { AvailabilityStatus, RequestStatus } from '../api/types';

export type BadgeTone = 'neutral' | 'sky' | 'emerald' | 'amber' | 'rose';

const TONE_CLASSES: Record<BadgeTone, string> = {
  neutral: 'bg-slate-800/90 text-slate-200 border-slate-600/50',
  sky: 'bg-sky-500/20 text-sky-200 border-sky-400/40',
  emerald: 'bg-emerald-500/20 text-emerald-200 border-emerald-400/40',
  amber: 'bg-amber-500/20 text-amber-200 border-amber-400/40',
  rose: 'bg-rose-500/20 text-rose-200 border-rose-400/40',
};

export function Badge({
  children,
  tone = 'neutral',
  className = '',
}: {
  children: React.ReactNode;
  tone?: BadgeTone;
  className?: string;
}) {
  return (
    <span
      className={`inline-flex items-center gap-1 rounded-full border px-2 py-0.5 text-[11px] font-semibold tracking-wide ${TONE_CLASSES[tone]} ${className}`}
    >
      {children}
    </span>
  );
}

export function AvailabilityBadge({ status }: { status?: AvailabilityStatus }) {
  switch (status) {
    case 'available':
      return <Badge tone="emerald">Available</Badge>;
    case 'partially_available':
      return <Badge tone="amber">Partial</Badge>;
    case 'requested':
      return <Badge tone="sky">Requested</Badge>;
    case 'pending':
      return <Badge tone="amber">Pending</Badge>;
    case 'blocklisted':
      return <Badge tone="rose">Blocklisted</Badge>;
    default:
      return null;
  }
}

export function RequestStatusBadge({ status }: { status: RequestStatus }) {
  switch (status) {
    case 'available':
      return <Badge tone="emerald">Available</Badge>;
    case 'approved':
    case 'queued':
      return <Badge tone="sky">{status === 'approved' ? 'Approved' : 'Queued'}</Badge>;
    case 'downloading':
    case 'processing':
      return <Badge tone="sky">{status === 'downloading' ? 'Downloading' : 'Processing'}</Badge>;
    case 'pending':
      return <Badge tone="amber">Pending</Badge>;
    case 'declined':
    case 'failed':
      return <Badge tone="rose">{status === 'declined' ? 'Declined' : 'Failed'}</Badge>;
    case 'cancelled':
      return <Badge tone="neutral">Cancelled</Badge>;
  }
}
