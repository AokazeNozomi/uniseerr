import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { Loader2, Pencil, Plus, Route as RouteIcon, Trash2 } from 'lucide-react';
import { useMemo, useState } from 'react';
import { useAuth } from '../../app/AuthGate';
import { apiFetch, ApiError } from '../../core/api/client';
import {
  createOverrideRule,
  deleteOverrideRule,
  listOverrideRules,
  updateOverrideRule,
  type OverrideRule,
  type OverrideRuleInput,
} from '../../core/api/parity';
import {
  MEDIA_DOMAINS,
  mediaDomainLabel,
  type MediaDomain,
  type ServiceInstance,
} from '../../core/api/types';
import { Badge } from '../../core/ui/Badge';
import { ConfirmDialog } from '../../core/ui/ConfirmDialog';
import { EmptyState } from '../../core/ui/EmptyState';
import { LoadingState } from '../../core/ui/LoadingState';
import { ModalDialog } from '../../core/ui/ModalDialog';
import { QueryErrorBanner } from '../../core/ui/QueryErrorBanner';
import { ToggleSwitch } from '../../core/ui/ToggleSwitch';
import { useToast } from '../../core/ui/ToastProvider';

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

export function OverrideRulesSection() {
  const auth = useAuth();
  const queryClient = useQueryClient();
  const { pushToast } = useToast();

  const [formOpen, setFormOpen] = useState(false);
  const [editing, setEditing] = useState<OverrideRule | null>(null);
  const [form, setForm] = useState<RuleFormState>(EMPTY_FORM);
  const [formError, setFormError] = useState<string | null>(null);
  const [deleteTarget, setDeleteTarget] = useState<OverrideRule | null>(null);
  const [togglingIds, setTogglingIds] = useState<ReadonlySet<string>>(() => new Set());

  const rulesQuery = useQuery({
    queryKey: ['admin-override-rules'],
    queryFn: ({ signal }) => listOverrideRules(signal),
  });

  const instancesQuery = useQuery({
    queryKey: ['admin-instances'],
    queryFn: () => apiFetch<{ items: ServiceInstance[] }>('/api/v1/instances'),
  });

  const availableInstances = useMemo(() => {
    const items = instancesQuery.data?.items ?? [];
    return items.filter(
      (instance) =>
        instance.enabled && (auth.effectiveAllowAdult || !instance.isAdult),
    );
  }, [instancesQuery.data?.items, auth.effectiveAllowAdult]);

  const instanceNames = useMemo(() => {
    const map = new Map<string, string>();
    for (const instance of instancesQuery.data?.items ?? []) {
      map.set(instance.id, instance.name);
    }
    return map;
  }, [instancesQuery.data?.items]);

  const sortedRules = useMemo(() => {
    const items = rulesQuery.data?.items ?? [];
    return [...items].sort((a, b) => a.priority - b.priority || Number(a.id) - Number(b.id));
  }, [rulesQuery.data?.items]);

  function openCreate() {
    setEditing(null);
    setForm(EMPTY_FORM);
    setFormError(null);
    setFormOpen(true);
  }

  function openEdit(rule: OverrideRule) {
    setEditing(rule);
    setForm(formFromRule(rule));
    setFormError(null);
    setFormOpen(true);
  }

  function closeForm() {
    setEditing(null);
    setForm(EMPTY_FORM);
    setFormError(null);
    setFormOpen(false);
  }

  const saveMutation = useMutation({
    mutationFn: (payload: OverrideRuleInput) =>
      editing ? updateOverrideRule(editing.id, payload) : createOverrideRule(payload),
    onSuccess: async () => {
      pushToast(editing ? 'Override rule updated' : 'Override rule created', 'success');
      closeForm();
      await queryClient.invalidateQueries({ queryKey: ['admin-override-rules'] });
    },
    onError: (error) => {
      const message = error instanceof ApiError ? error.message : 'Unable to save override rule';
      setFormError(message);
      pushToast(message, 'error');
    },
  });

  const toggleMutation = useMutation({
    mutationFn: ({ id, enabled }: { id: string; enabled: boolean }) =>
      updateOverrideRule(id, { enabled }),
    onMutate: ({ id }) => {
      setTogglingIds((prev) => new Set(prev).add(id));
    },
    onSuccess: async () => {
      await queryClient.invalidateQueries({ queryKey: ['admin-override-rules'] });
    },
    onError: (error) => {
      pushToast(
        error instanceof ApiError ? error.message : 'Unable to update override rule',
        'error',
      );
    },
    onSettled: (_data, _error, variables) => {
      setTogglingIds((prev) => {
        const next = new Set(prev);
        next.delete(variables.id);
        return next;
      });
    },
  });

  const deleteMutation = useMutation({
    mutationFn: (ruleId: string) => deleteOverrideRule(ruleId),
    onSuccess: async () => {
      pushToast('Override rule deleted', 'success');
      setDeleteTarget(null);
      await queryClient.invalidateQueries({ queryKey: ['admin-override-rules'] });
    },
    onError: (error) => {
      pushToast(
        error instanceof ApiError ? error.message : 'Unable to delete override rule',
        'error',
      );
    },
  });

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

  function handleSubmit(event: React.FormEvent) {
    event.preventDefault();
    const trimmedName = form.name.trim();
    if (!trimmedName) {
      setFormError('Rule name is required.');
      return;
    }
    if (!/^-?\d+$/.test(form.priority.trim())) {
      setFormError('Priority must be an integer.');
      return;
    }
    const priority = Number(form.priority.trim());
    if (!Number.isSafeInteger(priority)) {
      setFormError('Priority must be a valid integer.');
      return;
    }
    const rawUserIds = parseCsv(form.userIds);
    const userIds: number[] = [];
    for (const rawId of rawUserIds) {
      if (!/^\d+$/.test(rawId)) {
        setFormError('User IDs must be comma-separated positive integers.');
        return;
      }
      const parsedId = Number(rawId);
      if (!Number.isSafeInteger(parsedId) || parsedId <= 0) {
        setFormError('User IDs must be positive integers.');
        return;
      }
      userIds.push(parsedId);
    }

    setFormError(null);
    saveMutation.mutate({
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

  if (rulesQuery.isLoading) {
    return <LoadingState label="Loading override rules…" />;
  }

  if (rulesQuery.isError) {
    return (
      <QueryErrorBanner
        error={rulesQuery.error}
        fallbackMessage="Unable to load override rules."
        onRetry={() => void rulesQuery.refetch()}
      />
    );
  }

  return (
    <div className="space-y-5">
      <div className="flex flex-wrap items-center justify-between gap-3">
        <div>
          <h2 className="text-base font-semibold text-white">Request Override Rules</h2>
          <p className="mt-0.5 text-xs text-slate-400">
            Rules are evaluated in ascending priority order. The first matching enabled rule
            overrides routing, quality profile, root folder, tags, or KeigoSub translation.
          </p>
        </div>
        <button
          type="button"
          onClick={openCreate}
          className="inline-flex items-center gap-1.5 rounded-xl bg-sky-600 px-4 py-2 text-sm font-semibold text-white transition hover:bg-sky-500"
        >
          <Plus className="h-4 w-4" aria-hidden="true" />
          Add Override Rule
        </button>
      </div>

      {sortedRules.length === 0 ? (
        <EmptyState
          icon={RouteIcon}
          title="No override rules configured"
          description="Create a rule to automatically route matching requests to specific service instances, folders, or profiles."
        />
      ) : (
        <div className="space-y-3">
          {sortedRules.map((rule) => {
            const targetName = rule.actions.targetInstanceId
              ? (instanceNames.get(rule.actions.targetInstanceId) ?? rule.actions.targetInstanceId)
              : null;
            return (
              <div
                key={rule.id}
                className="flex flex-wrap items-start justify-between gap-4 rounded-2xl border border-slate-800/90 bg-[#141c2f] p-4"
              >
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
                      <Badge tone="neutral">
                        Providers: {rule.conditions.providerIds.join(', ')}
                      </Badge>
                    ) : null}
                    {rule.conditions.genres.length > 0 ? (
                      <Badge tone="neutral">Genres: {rule.conditions.genres.join(', ')}</Badge>
                    ) : null}
                    {rule.conditions.languages.length > 0 ? (
                      <Badge tone="neutral">
                        Lang: {rule.conditions.languages.join(', ')}
                      </Badge>
                    ) : null}
                    {rule.conditions.is4k === true ? <Badge tone="amber">4K</Badge> : null}
                    {rule.conditions.is4k === false ? <Badge tone="neutral">Non-4K</Badge> : null}
                    {rule.conditions.isAdult === true && auth.effectiveAllowAdult ? (
                      <Badge tone="rose">18+</Badge>
                    ) : null}
                    {rule.conditions.isAdult === false ? (
                      <Badge tone="emerald">SFW only</Badge>
                    ) : null}
                  </div>
                  <div className="flex flex-wrap gap-3 text-xs text-slate-400">
                    {targetName ? (
                      <span>
                        Target: <strong className="text-slate-200">{targetName}</strong>
                      </span>
                    ) : null}
                    {rule.actions.qualityProfileId ? (
                      <span>
                        Profile:{' '}
                        <strong className="text-slate-200">{rule.actions.qualityProfileId}</strong>
                      </span>
                    ) : null}
                    {rule.actions.rootFolderPath ? (
                      <span>
                        Folder:{' '}
                        <strong className="text-slate-200">{rule.actions.rootFolderPath}</strong>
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
                        <strong className="text-slate-200">
                          {rule.actions.translate ? 'Yes' : 'No'}
                        </strong>
                      </span>
                    ) : null}
                  </div>
                </div>

                <div className="flex items-center gap-2.5">
                  <ToggleSwitch
                    size="sm"
                    checked={rule.enabled}
                    disabled={togglingIds.has(rule.id)}
                    onChange={(enabled) => toggleMutation.mutate({ id: rule.id, enabled })}
                    label={`Enable ${rule.name}`}
                  />
                  <button
                    type="button"
                    aria-label={`Edit ${rule.name}`}
                    onClick={() => openEdit(rule)}
                    className="rounded-lg border border-slate-700 bg-[#0b0f19] p-2 text-slate-300 transition hover:bg-slate-800 hover:text-white"
                  >
                    <Pencil className="h-4 w-4" aria-hidden="true" />
                  </button>
                  <button
                    type="button"
                    aria-label={`Delete ${rule.name}`}
                    onClick={() => setDeleteTarget(rule)}
                    className="rounded-lg border border-rose-500/30 bg-rose-500/10 p-2 text-rose-300 transition hover:bg-rose-500/20"
                  >
                    <Trash2 className="h-4 w-4" aria-hidden="true" />
                  </button>
                </div>
              </div>
            );
          })}
        </div>
      )}

      <ModalDialog
        open={formOpen}
        title={editing ? 'Edit Override Rule' : 'Add Override Rule'}
        subtitle="Leave condition fields blank to match any request."
        onClose={closeForm}
        dismissible={!saveMutation.isPending}
        maxWidthClass="max-w-2xl"
      >
        <form onSubmit={handleSubmit} className="space-y-5">
          {formError ? (
            <p
              role="alert"
              className="rounded-xl border border-rose-500/40 bg-rose-500/10 px-3.5 py-2.5 text-sm text-rose-200"
            >
              {formError}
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
              <label
                htmlFor="rule-priority"
                className="mb-1 block text-xs font-medium text-slate-300"
              >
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
              <label
                htmlFor="rule-providers"
                className="mb-1 block text-xs font-medium text-slate-300"
              >
                Provider IDs (comma-separated)
              </label>
              <input
                id="rule-providers"
                type="text"
                value={form.providerIds}
                onChange={(event) =>
                  setForm((prev) => ({ ...prev, providerIds: event.target.value }))
                }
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
              <label
                htmlFor="rule-languages"
                className="mb-1 block text-xs font-medium text-slate-300"
              >
                Languages (comma-separated)
              </label>
              <input
                id="rule-languages"
                type="text"
                value={form.languages}
                onChange={(event) =>
                  setForm((prev) => ({ ...prev, languages: event.target.value }))
                }
                placeholder="ja, en"
                className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
              />
            </div>
            <div>
              <label
                htmlFor="rule-user-ids"
                className="mb-1 block text-xs font-medium text-slate-300"
              >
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
              <label
                htmlFor="rule-is-adult"
                className="mb-1 block text-xs font-medium text-slate-300"
              >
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
                {auth.effectiveAllowAdult ? <option value="true">18+ only</option> : null}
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
              disabled={saveMutation.isPending}
              onClick={closeForm}
              className="rounded-xl border border-slate-700 bg-slate-900/60 px-4 py-2 text-sm font-medium text-slate-200 transition hover:bg-slate-800 disabled:opacity-50"
            >
              Cancel
            </button>
            <button
              type="submit"
              disabled={saveMutation.isPending}
              className="inline-flex items-center gap-2 rounded-xl bg-sky-600 px-4 py-2 text-sm font-semibold text-white transition hover:bg-sky-500 disabled:opacity-60"
            >
              {saveMutation.isPending ? (
                <Loader2 className="h-4 w-4 animate-spin" aria-hidden="true" />
              ) : null}
              {editing ? 'Save Changes' : 'Create Rule'}
            </button>
          </div>
        </form>
      </ModalDialog>

      <ConfirmDialog
        open={deleteTarget !== null}
        title="Delete Override Rule"
        description={
          <>
            Are you sure you want to delete{' '}
            <strong className="text-white">{deleteTarget?.name}</strong>? Future requests will no
            longer match this rule.
          </>
        }
        confirmLabel="Delete"
        busy={deleteMutation.isPending}
        onCancel={() => setDeleteTarget(null)}
        onConfirm={() => {
          if (deleteTarget) {
            deleteMutation.mutate(deleteTarget.id);
          }
        }}
      />
    </div>
  );
}
