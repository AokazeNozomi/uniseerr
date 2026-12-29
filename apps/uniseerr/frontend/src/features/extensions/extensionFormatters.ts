import type { InstalledExtension } from '../../core/api/types';
import type { BadgeTone } from '../../core/ui/Badge';

export function formatVersion(version: string): string {
  const trimmed = version.trim();
  if (!trimmed) {
    return '—';
  }
  return trimmed.startsWith('v') || trimmed.startsWith('V') ? trimmed : `v${trimmed}`;
}

export function formatLanguages(languages: readonly string[]): string {
  if (languages.length === 0) {
    return '—';
  }
  if (languages.length <= 3) {
    return languages.join(', ');
  }
  return `${languages.slice(0, 3).join(', ')} +${languages.length - 3}`;
}

export function ratingTone(rating: string): BadgeTone {
  switch (rating) {
    case 'safe':
      return 'sky';
    case 'adult':
      return 'rose';
    default:
      return 'amber';
  }
}

export function extensionStatusBadge(extension: InstalledExtension): {
  label: string;
  tone: BadgeTone;
} {
  if (extension.status === 'approved' && extension.enabled) {
    return { label: 'Approved', tone: 'emerald' };
  }
  if (extension.status === 'pending_approval') {
    return { label: 'Pending Approval', tone: 'amber' };
  }
  return { label: 'Disabled', tone: 'neutral' };
}
