import { Badge as BaseBadge, type BadgeProps, type BadgeTone } from '@uniseerr/arr-ui/primitives';
import type { AvailabilityStatus, RequestStatus } from '../api/types';

export type { BadgeTone };

export function Badge({ size = 'sm', ...props }: BadgeProps) {
  return <BaseBadge size={size} {...props} />;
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
