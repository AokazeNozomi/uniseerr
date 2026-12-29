import { Modal, ToggleSwitch } from '@uniseerr/arr-ui/primitives';
import { Loader2 } from 'lucide-react';
import { useState, type FormEvent } from 'react';
import type { OverrideRule, OverrideRuleInput } from '../../core/api/overrideRules';
import {
  MEDIA_DOMAINS,
  type MediaDomain,
  type ServiceInstance,
} from '../../core/api/types';

type TriState = 'any' | 'true' | 'false';

interface RuleFormState {
  name: string;
  priority: string;
  enabled: boolean;
  mediaTypes: MediaDomain[];
  providerIds: string;
  genres: string;
  languages: string;
  userIds: string;
  isAdult: TriState;
  is4k: TriState;
  targetInstanceId: string;
  qualityProfileId: string;
  rootFolderPath: string;
  tags: string;
  translate: TriState;
}

const EMPTY_FORM: RuleFormState = {
  name: '',
  priority: '100',
  enabled: true,
  mediaTypes: [],
  providerIds: '',
  genres: '',
  languages: '',
  userIds: '',
  isAdult: 'any',
  is4k: 'any',
  targetInstanceId: '',
  qualityProfileId: '',
  rootFolderPath: '',
  tags: '',
  translate: 'any',
};

function toTriState(value?: boolean | null): TriState {
  if (value === true) {
    return 'true';
  }
  if (value === false) {
    return 'false';
  }
  return 'any';
}

function fromTriState(value: TriState): boolean | null {
  if (value === 'true') {
    return true;
  }
  if (value === 'false') {
    return false;
  }
  return null;
}

function parseCsv(raw: string): string[] {
  return raw
    .split(',')
    .map((entry) => entry.trim())
    .filter((entry) => entry.length > 0);
}

function formFromRule(rule: OverrideRule): RuleFormState {
  return {
    name: rule.name,
    priority: String(rule.priority),
    enabled: rule.enabled,
    mediaTypes: [...rule.conditions.mediaTypes],
    providerIds: rule.conditions.providerIds.join(', '),
    genres: rule.conditions.genres.join(', '),
    languages: rule.conditions.languages.join(', '),
    userIds: rule.conditions.userIds.join(', '),
    isAdult: toTriState(rule.conditions.isAdult),
    is4k: toTriState(rule.conditions.is4k),
    targetInstanceId: rule.actions.targetInstanceId ?? '',
    qualityProfileId: rule.actions.qualityProfileId ?? '',
    rootFolderPath: rule.actions.rootFolderPath ?? '',
    tags: rule.actions.tags.join(', '),
    translate: toTriState(rule.actions.translate),
  };
}

export function OverrideRuleFormModal({
  editing,
  availableInstances,
  instanceNames,
  effectiveAllowAdult,
  isPending,
  serverError,
  onClose,
  onSubmit,
}: {
  editing: OverrideRule | null;
  availableInstances: ServiceInstance[];
  instanceNames: ReadonlyMap<string, string>;
  effectiveAllowAdult: boolean;
  isPending: boolean;
  serverError: string | null;
  onClose: () => void;
  onSubmit: (editingId: string | null, payload: OverrideRuleInput) => void;
}) {
  const [form, setForm] = useState<RuleFormState>(() =>
    editing ? formFromRule(editing) : EMPTY_FORM,
  );
  const [validationError, setValidationError] = useState<string | null>(null);

  const hasPreservedTargetInstance =
    form.targetInstanceId.length > 0 &&
    !availableInstances.some((instance) => instance.id === form.targetInstanceId);
  const displayedError = validationError ?? serverError;

  function toggleMediaType(domain: MediaDomain, checked: boolean) {
    setForm((prev) => ({
      ...prev,
      mediaTypes: checked
        ? prev.mediaTypes.includes(domain)
          ? prev.mediaTypes
          : [...prev.mediaTypes, domain]
        : prev.mediaTypes.filter((entry) => entry !== domain),
    }));
  }

  function handleSubmit(event: FormEvent) {
    event.preventDefault();
    const trimmedName = form.name.trim();
    if (!trimmedName) {
      setValidationError('Rule name is required.');
      return;
    }
    if (!/^-?\d+$/.test(form.priority.trim())) {
      setValidationError('Priority must be an integer.');
      return;
    }
    const priority = Number(form.priority.trim());
    if (!Number.isSafeInteger(priority)) {
      setValidationError('Priority must be a valid integer.');
      return;
    }
    const rawUserIds = parseCsv(form.userIds);
    const userIds: number[] = [];
    for (const rawId of rawUserIds) {
      if (!/^\d+$/.test(rawId)) {
        setValidationError('User IDs must be comma-separated positive integers.');
        return;
      }
      const parsedId = Number(rawId);
      if (!Number.isSafeInteger(parsedId) || parsedId <= 0) {
        setValidationError('User IDs must be positive integers.');
        return;
      }
      userIds.push(parsedId);
    }

    setValidationError(null);
    onSubmit(editing?.id ?? null, {
      name: trimmedName,
      priority,
      enabled: form.enabled,
      conditions: {
        mediaTypes: form.mediaTypes,
        providerIds: parseCsv(form.providerIds),
        genres: parseCsv(form.genres),
        languages: parseCsv(form.languages),
        userIds,
        isAdult: fromTriState(form.isAdult),
        is4k: fromTriState(form.is4k),
      },
      actions: {
        targetInstanceId: form.targetInstanceId.trim() || null,
        qualityProfileId: form.qualityProfileId.trim() || null,
        rootFolderPath: form.rootFolderPath.trim() || null,
        tags: parseCsv(form.tags),
        translate: fromTriState(form.translate),
      },
    });
  }

  return (
    <Modal
      open
      title={editing ? 'Edit Override Rule' : 'Add Override Rule'}
      subtitle="Leave condition fields blank to match any request."
      onClose={onClose}
      dismissible={!isPending}
      maxWidthClass="max-w-2xl"
    >
      <form onSubmit={handleSubmit} className="space-y-5">
        {displayedError ? (
          <p
            role="alert"
            className="rounded-xl border border-rose-500/40 bg-rose-500/10 px-3.5 py-2.5 text-sm text-rose-200"
          >
            {displayedError}
          </p>
        ) : null}

        <div className="grid gap-4 sm:grid-cols-3">
          <div className="sm:col-span-2">
            <label htmlFor="rule-name" className="mb-1 block text-xs font-medium text-slate-300">
              Rule Name
            </label>
            <input
              id="rule-name"
              type="text"
              value={form.name}
              onChange={(event) => setForm((prev) => ({ ...prev, name: event.target.value }))}
              placeholder="Anime 4K Route"
              className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
            />
          </div>
          <div>
            <label htmlFor="rule-priority" className="mb-1 block text-xs font-medium text-slate-300">
              Priority
            </label>
            <input
              id="rule-priority"
              type="number"
              value={form.priority}
              onChange={(event) => setForm((prev) => ({ ...prev, priority: event.target.value }))}
              className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2 text-sm text-white focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
            />
          </div>
        </div>

        <fieldset className="space-y-2">
          <legend className="text-xs font-medium text-slate-300">Media Types</legend>
          <div className="flex flex-wrap gap-2">
            {MEDIA_DOMAINS.map((domain) => (
              <label
                key={domain.value}
                className="inline-flex cursor-pointer items-center gap-2 rounded-xl border border-slate-700/80 bg-[#0b0f19] px-3 py-1.5 text-xs font-medium text-slate-200"
              >
                <input
                  type="checkbox"
                  checked={form.mediaTypes.includes(domain.value)}
                  onChange={(event) => toggleMediaType(domain.value, event.target.checked)}
                  className="h-3.5 w-3.5 rounded border-slate-600 bg-slate-900 text-sky-500 focus:ring-sky-500"
                />
                {domain.label}
              </label>
            ))}
          </div>
        </fieldset>

        <div className="grid gap-4 sm:grid-cols-2">
          <div>
            <label htmlFor="rule-providers" className="mb-1 block text-xs font-medium text-slate-300">
              Provider IDs (comma-separated)
            </label>
            <input
              id="rule-providers"
              type="text"
              value={form.providerIds}
              onChange={(event) => setForm((prev) => ({ ...prev, providerIds: event.target.value }))}
              placeholder="tmdb, anilist"
              className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
            />
          </div>
          <div>
            <label htmlFor="rule-genres" className="mb-1 block text-xs font-medium text-slate-300">
              Genres (comma-separated)
            </label>
            <input
              id="rule-genres"
              type="text"
              value={form.genres}
              onChange={(event) => setForm((prev) => ({ ...prev, genres: event.target.value }))}
              placeholder="Sci-Fi, Animation"
              className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
            />
          </div>
          <div>
            <label htmlFor="rule-languages" className="mb-1 block text-xs font-medium text-slate-300">
              Languages (comma-separated)
            </label>
            <input
              id="rule-languages"
              type="text"
              value={form.languages}
              onChange={(event) => setForm((prev) => ({ ...prev, languages: event.target.value }))}
              placeholder="ja, en"
              className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
            />
          </div>
          <div>
            <label htmlFor="rule-user-ids" className="mb-1 block text-xs font-medium text-slate-300">
              User IDs (comma-separated)
            </label>
            <input
              id="rule-user-ids"
              type="text"
              value={form.userIds}
              onChange={(event) => setForm((prev) => ({ ...prev, userIds: event.target.value }))}
              placeholder="1, 2"
              className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
            />
          </div>
          <div>
            <label htmlFor="rule-is-adult" className="mb-1 block text-xs font-medium text-slate-300">
              Adult Content Filter
            </label>
            <select
              id="rule-is-adult"
              value={form.isAdult}
              onChange={(event) =>
                setForm((prev) => ({ ...prev, isAdult: event.target.value as TriState }))
              }
              className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2 text-sm text-white focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
            >
              <option value="any">Any</option>
              <option value="false">SFW only</option>
              {effectiveAllowAdult ? <option value="true">18+ only</option> : null}
            </select>
          </div>
          <div>
            <label htmlFor="rule-is-4k" className="mb-1 block text-xs font-medium text-slate-300">
              4K Filter
            </label>
            <select
              id="rule-is-4k"
              value={form.is4k}
              onChange={(event) =>
                setForm((prev) => ({ ...prev, is4k: event.target.value as TriState }))
              }
              className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2 text-sm text-white focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
            >
              <option value="any">Any</option>
              <option value="true">4K only</option>
              <option value="false">Non-4K only</option>
            </select>
          </div>
        </div>

        <div className="border-t border-slate-800 pt-4">
          <h3 className="mb-3 text-xs font-semibold uppercase tracking-wider text-slate-400">
            Actions
          </h3>
          <div className="grid gap-4 sm:grid-cols-2">
            <div>
              <label
                htmlFor="rule-target-instance"
                className="mb-1 block text-xs font-medium text-slate-300"
              >
                Target Instance
              </label>
              <select
                id="rule-target-instance"
                value={form.targetInstanceId}
                onChange={(event) =>
                  setForm((prev) => ({ ...prev, targetInstanceId: event.target.value }))
                }
                className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2 text-sm text-white focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
              >
                <option value="">Keep default instance</option>
                {hasPreservedTargetInstance ? (
                  <option value={form.targetInstanceId}>
                    {instanceNames.get(form.targetInstanceId) ?? form.targetInstanceId} (unavailable)
                  </option>
                ) : null}
                {availableInstances.map((instance) => (
                  <option key={instance.id} value={instance.id}>
                    {instance.name} ({instance.kind})
                  </option>
                ))}
              </select>
            </div>
            <div>
              <label
                htmlFor="rule-quality-profile"
                className="mb-1 block text-xs font-medium text-slate-300"
              >
                Quality Profile ID
              </label>
              <input
                id="rule-quality-profile"
                type="text"
                value={form.qualityProfileId}
                onChange={(event) =>
                  setForm((prev) => ({ ...prev, qualityProfileId: event.target.value }))
                }
                placeholder="Optional profile ID"
                className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
              />
            </div>
            <div>
              <label
                htmlFor="rule-root-folder"
                className="mb-1 block text-xs font-medium text-slate-300"
              >
                Root Folder Path
              </label>
              <input
                id="rule-root-folder"
                type="text"
                value={form.rootFolderPath}
                onChange={(event) =>
                  setForm((prev) => ({ ...prev, rootFolderPath: event.target.value }))
                }
                placeholder="/movies-4k"
                className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
              />
            </div>
            <div>
              <label htmlFor="rule-tags" className="mb-1 block text-xs font-medium text-slate-300">
                Tags (comma-separated)
              </label>
              <input
                id="rule-tags"
                type="text"
                value={form.tags}
                onChange={(event) => setForm((prev) => ({ ...prev, tags: event.target.value }))}
                placeholder="4k, auto"
                className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
              />
            </div>
            <div>
              <label
                htmlFor="rule-translate"
                className="mb-1 block text-xs font-medium text-slate-300"
              >
                KeigoSub Translation
              </label>
              <select
                id="rule-translate"
                value={form.translate}
                onChange={(event) =>
                  setForm((prev) => ({ ...prev, translate: event.target.value as TriState }))
                }
                className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2 text-sm text-white focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
              >
                <option value="any">No override</option>
                <option value="true">Enable translation</option>
                <option value="false">Disable translation</option>
              </select>
            </div>
            <div className="flex items-end pb-1">
              <div className="flex items-center gap-3">
                <ToggleSwitch
                  id="rule-enabled"
                  checked={form.enabled}
                  onChange={(enabled) => setForm((prev) => ({ ...prev, enabled }))}
                  label="Rule enabled"
                />
                <label htmlFor="rule-enabled" className="text-sm text-slate-200">
                  Enabled
                </label>
              </div>
            </div>
          </div>
        </div>

        <div className="flex justify-end gap-2.5 pt-2">
          <button
            type="button"
            disabled={isPending}
            onClick={onClose}
            className="rounded-xl border border-slate-700 bg-slate-900/60 px-4 py-2 text-sm font-medium text-slate-200 transition hover:bg-slate-800 disabled:opacity-50"
          >
            Cancel
          </button>
          <button
            type="submit"
            disabled={isPending}
            className="inline-flex items-center gap-2 rounded-xl bg-sky-600 px-4 py-2 text-sm font-semibold text-white transition hover:bg-sky-500 disabled:opacity-60"
          >
            {isPending ? (
              <Loader2 className="h-4 w-4 animate-spin" aria-hidden="true" />
            ) : null}
            {editing ? 'Save Changes' : 'Create Rule'}
          </button>
        </div>
      </form>
    </Modal>
  );
}
