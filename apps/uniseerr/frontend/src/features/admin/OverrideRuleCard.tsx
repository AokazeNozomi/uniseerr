import { ToggleSwitch } from '@uniseerr/arr-ui/primitives';
import { Pencil, Trash2 } from 'lucide-react';
import type { OverrideRule } from '../../core/api/overrideRules';
import { mediaDomainLabel } from '../../core/api/types';
import { Badge } from '../../core/ui/Badge';

export function OverrideRuleCard({
  rule,
  targetName,
  effectiveAllowAdult,
  toggling,
  onToggle,
  onEdit,
  onDelete,
}: {
  rule: OverrideRule;
  targetName: string | null;
  effectiveAllowAdult: boolean;
  toggling: boolean;
  onToggle: (enabled: boolean) => void;
  onEdit: () => void;
  onDelete: () => void;
}) {
  return (
    <div className="flex flex-wrap items-start justify-between gap-4 rounded-2xl border border-slate-800/90 bg-[#141c2f] p-4">
      <div className="min-w-0 flex-1 space-y-2">
        <div className="flex flex-wrap items-center gap-2">
          <Badge tone="sky">Priority {rule.priority}</Badge>
          <span className="font-semibold text-white">{rule.name}</span>
          {!rule.enabled ? <Badge tone="neutral">Disabled</Badge> : null}
        </div>
        <div className="flex flex-wrap gap-1.5 text-xs">
          {rule.conditions.mediaTypes.map((domain) => (
            <Badge key={domain} tone="neutral">
              {mediaDomainLabel(domain)}
            </Badge>
          ))}
          {rule.conditions.providerIds.length > 0 ? (
            <Badge tone="neutral">Providers: {rule.conditions.providerIds.join(', ')}</Badge>
          ) : null}
          {rule.conditions.genres.length > 0 ? (
            <Badge tone="neutral">Genres: {rule.conditions.genres.join(', ')}</Badge>
          ) : null}
          {rule.conditions.languages.length > 0 ? (
            <Badge tone="neutral">Lang: {rule.conditions.languages.join(', ')}</Badge>
          ) : null}
          {rule.conditions.is4k === true ? <Badge tone="amber">4K</Badge> : null}
          {rule.conditions.is4k === false ? <Badge tone="neutral">Non-4K</Badge> : null}
          {rule.conditions.isAdult === true && effectiveAllowAdult ? (
            <Badge tone="rose">18+</Badge>
          ) : null}
          {rule.conditions.isAdult === false ? <Badge tone="emerald">SFW only</Badge> : null}
        </div>
        <div className="flex flex-wrap gap-3 text-xs text-slate-400">
          {targetName ? (
            <span>
              Target: <strong className="text-slate-200">{targetName}</strong>
            </span>
          ) : null}
          {rule.actions.qualityProfileId ? (
            <span>
              Profile: <strong className="text-slate-200">{rule.actions.qualityProfileId}</strong>
            </span>
          ) : null}
          {rule.actions.rootFolderPath ? (
            <span>
              Folder: <strong className="text-slate-200">{rule.actions.rootFolderPath}</strong>
            </span>
          ) : null}
          {rule.actions.tags.length > 0 ? (
            <span>
              Tags: <strong className="text-slate-200">{rule.actions.tags.join(', ')}</strong>
            </span>
          ) : null}
          {rule.actions.translate !== null && rule.actions.translate !== undefined ? (
            <span>
              Translate:{' '}
              <strong className="text-slate-200">{rule.actions.translate ? 'Yes' : 'No'}</strong>
            </span>
          ) : null}
        </div>
      </div>

      <div className="flex items-center gap-2.5">
        <ToggleSwitch
          size="sm"
          checked={rule.enabled}
          disabled={toggling}
          onChange={onToggle}
          label={`Enable ${rule.name}`}
        />
        <button
          type="button"
          aria-label={`Edit ${rule.name}`}
          onClick={onEdit}
          className="rounded-lg border border-slate-700 bg-[#0b0f19] p-2 text-slate-300 transition hover:bg-slate-800 hover:text-white"
        >
          <Pencil className="h-4 w-4" aria-hidden="true" />
        </button>
        <button
          type="button"
          aria-label={`Delete ${rule.name}`}
          onClick={onDelete}
          className="rounded-lg border border-rose-500/30 bg-rose-500/10 p-2 text-rose-300 transition hover:bg-rose-500/20"
        >
          <Trash2 className="h-4 w-4" aria-hidden="true" />
        </button>
      </div>
    </div>
  );
}
