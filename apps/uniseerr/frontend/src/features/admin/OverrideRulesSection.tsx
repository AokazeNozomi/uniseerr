import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { ConfirmDialog, useToast } from '@uniseerr/arr-ui/primitives';
import { Plus, Route as RouteIcon } from 'lucide-react';
import { useMemo, useState } from 'react';
import { useAuth } from '../../app/AuthGate';
import { ApiError } from '../../core/api/client';
import { listInstances } from '../../core/api/instances';
import {
  createOverrideRule,
  deleteOverrideRule,
  listOverrideRules,
  updateOverrideRule,
  type OverrideRule,
  type OverrideRuleInput,
} from '../../core/api/overrideRules';
import { queryKeys } from '../../core/api/queryKeys';
import type { ServiceInstanceKind } from '../../core/api/types';
import { EmptyState } from '../../core/ui/EmptyState';
import { LoadingState } from '../../core/ui/LoadingState';
import { QueryErrorBanner } from '../../core/ui/QueryErrorBanner';
import { OverrideRuleCard } from './OverrideRuleCard';
import { OverrideRuleFormModal } from './OverrideRuleFormModal';

const MEDIA_SERVER_KINDS: ReadonlySet<ServiceInstanceKind> = new Set([
  'jellyfin',
  'komga',
  'shoko',
]);

export function OverrideRulesSection() {
  const auth = useAuth();
  const queryClient = useQueryClient();
  const { pushToast } = useToast();

  const [formOpen, setFormOpen] = useState(false);
  const [editing, setEditing] = useState<OverrideRule | null>(null);
  const [formError, setFormError] = useState<string | null>(null);
  const [deleteTarget, setDeleteTarget] = useState<OverrideRule | null>(null);
  const [togglingIds, setTogglingIds] = useState<ReadonlySet<string>>(() => new Set());

  const rulesQuery = useQuery({
    queryKey: queryKeys.adminOverrideRules,
    queryFn: ({ signal }) => listOverrideRules(signal),
  });

  const instancesQuery = useQuery({
    queryKey: queryKeys.adminInstances,
    queryFn: ({ signal }) => listInstances(signal),
  });

  const availableInstances = useMemo(() => {
    const items = instancesQuery.data?.items ?? [];
    return items.filter(
      (instance) =>
        instance.enabled &&
        !MEDIA_SERVER_KINDS.has(instance.kind) &&
        (auth.effectiveAllowAdult || !instance.isAdult),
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
    setFormError(null);
    setFormOpen(true);
  }

  function openEdit(rule: OverrideRule) {
    setEditing(rule);
    setFormError(null);
    setFormOpen(true);
  }

  function closeForm() {
    setEditing(null);
    setFormError(null);
    setFormOpen(false);
  }

  const saveMutation = useMutation({
    mutationFn: ({
      editingId,
      payload,
    }: {
      editingId: string | null;
      payload: OverrideRuleInput;
    }) => (editingId ? updateOverrideRule(editingId, payload) : createOverrideRule(payload)),
    onSuccess: async (_data, variables) => {
      pushToast(
        variables.editingId ? 'Override rule updated' : 'Override rule created',
        'success',
      );
      closeForm();
      await queryClient.invalidateQueries({ queryKey: queryKeys.adminOverrideRules });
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
      await queryClient.invalidateQueries({ queryKey: queryKeys.adminOverrideRules });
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
      await queryClient.invalidateQueries({ queryKey: queryKeys.adminOverrideRules });
    },
    onError: (error) => {
      pushToast(
        error instanceof ApiError ? error.message : 'Unable to delete override rule',
        'error',
      );
    },
  });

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
              <OverrideRuleCard
                key={rule.id}
                rule={rule}
                targetName={targetName}
                effectiveAllowAdult={auth.effectiveAllowAdult}
                toggling={togglingIds.has(rule.id)}
                onToggle={(enabled) => toggleMutation.mutate({ id: rule.id, enabled })}
                onEdit={() => openEdit(rule)}
                onDelete={() => setDeleteTarget(rule)}
              />
            );
          })}
        </div>
      )}

      {formOpen ? (
        <OverrideRuleFormModal
          key={editing?.id ?? 'new'}
          editing={editing}
          availableInstances={availableInstances}
          instanceNames={instanceNames}
          effectiveAllowAdult={auth.effectiveAllowAdult}
          isPending={saveMutation.isPending}
          serverError={formError}
          onClose={closeForm}
          onSubmit={(editingId, payload) => saveMutation.mutate({ editingId, payload })}
        />
      ) : null}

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
