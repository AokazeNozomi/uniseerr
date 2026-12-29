import { useMutation, useQuery, useQueryClient, type QueryClient } from '@tanstack/react-query';
import { Loader2, PlugZap, Plus, RefreshCw, Search, Server, X } from 'lucide-react';
import { useMemo, useRef, useState } from 'react';
import { apiFetch, ApiError } from '../../core/api/client';
import type {
  InstanceOptions,
  InstanceTestResult,
  LibrarySyncSummary,
  ServiceInstance,
  ServiceInstanceInput,
  ServiceInstanceKind,
  ServiceInstanceUpdateInput,
} from '../../core/api/types';
import { useDebouncedValue } from '../../core/hooks/useDebouncedValue';
import { ConfirmDialog } from '../../core/ui/ConfirmDialog';
import { EmptyState } from '../../core/ui/EmptyState';
import { LoadingState } from '../../core/ui/LoadingState';
import { ModalDialog } from '../../core/ui/ModalDialog';
import { QueryErrorBanner } from '../../core/ui/QueryErrorBanner';
import { useToast } from '../../core/ui/ToastProvider';
import { formatInstanceTestMessage, InstanceCard } from './InstanceCard';
import {
  extractOrigin,
  InstanceForm,
  type InstanceFormValues,
} from './InstanceForm';

const INSTANCE_DEPENDENT_QUERY_KEYS = [
  ['admin-instances'],
  ['discover'],
  ['catalog-browse'],
  ['search'],
  ['requests'],
  ['media-detail'],
] as const;

const MEDIA_SERVER_KINDS: ReadonlySet<ServiceInstanceKind> = new Set([
  'jellyfin',
  'komga',
  'shoko',
]);

function invalidateInstanceDependentQueries(queryClient: QueryClient): Promise<unknown[]> {
  return Promise.all(
    INSTANCE_DEPENDENT_QUERY_KEYS.map((queryKey) => queryClient.invalidateQueries({ queryKey })),
  );
}

const EMPTY_FORM: InstanceFormValues = {
  name: '',
  kind: 'radarr',
  baseUrl: '',
  publicUrl: '',
  apiKey: '',
  webhookSecret: '',
  clearApiKey: false,
  clearWebhookSecret: false,
  enabled: true,
  isDefault: false,
  is4k: false,
  isAdult: false,
  defaultRootFolder: '',
  defaultQualityProfileId: '',
  defaultScryerQualityProfileId: '',
  defaultScryerLibraryId: '',
  defaultTags: '',
};

const POSITIVE_INTEGER_PATTERN = /^[1-9]\d*$/;

function parsePositiveQualityProfileId(raw: string): number | null {
  const trimmed = raw.trim();
  if (!POSITIVE_INTEGER_PATTERN.test(trimmed)) {
    return null;
  }
  const parsed = Number(trimmed);
  return Number.isSafeInteger(parsed) ? parsed : null;
}

function parseTagsCsv(raw: string): string[] {
  return raw
    .split(',')
    .map((entry) => entry.trim())
    .filter((entry) => entry.length > 0);
}

export function InstancesSection() {
  const queryClient = useQueryClient();
  const { pushToast } = useToast();

  const [formOpen, setFormOpen] = useState(false);
  const [editing, setEditing] = useState<ServiceInstance | null>(null);
  const [values, setValues] = useState<InstanceFormValues>(EMPTY_FORM);
  const [searchInput, setSearchInput] = useState('');
  const debouncedSearch = useDebouncedValue(searchInput, 150);
  const [deleteTarget, setDeleteTarget] = useState<ServiceInstance | null>(null);
  const [testingIds, setTestingIds] = useState<ReadonlySet<string>>(() => new Set());
  const [testingAll, setTestingAll] = useState(false);
  const [liveResults, setLiveResults] = useState<Record<string, { ok: boolean; message: string }>>(
    {},
  );
  const [testAllSummary, setTestAllSummary] = useState<{
    total: number;
    passed: number;
    failed: number;
  } | null>(null);
  const [fetchedOptions, setFetchedOptions] = useState<InstanceOptions | null>(null);
  const [fetchingOptions, setFetchingOptions] = useState(false);
  const [fetchOptionsError, setFetchOptionsError] = useState<string | null>(null);
  const [formError, setFormError] = useState<string | null>(null);

  const apiKeyInput = useRef<HTMLInputElement>(null);
  const activeEditingIdRef = useRef<string | null>(null);

  const instancesQuery = useQuery({
    queryKey: ['admin-instances'],
    queryFn: () => apiFetch<{ items: ServiceInstance[] }>('/api/v1/instances'),
  });

  const resetForm = () => {
    activeEditingIdRef.current = null;
    setEditing(null);
    setValues(EMPTY_FORM);
    setFetchedOptions(null);
    setFetchOptionsError(null);
    setFormError(null);
    setFormOpen(false);
  };

  const openCreateModal = () => {
    activeEditingIdRef.current = null;
    setEditing(null);
    setValues(EMPTY_FORM);
    setFetchedOptions(null);
    setFetchOptionsError(null);
    setFormError(null);
    setFormOpen(true);
  };

  const loadForEdit = (instance: ServiceInstance) => {
    activeEditingIdRef.current = instance.id;
    setEditing(instance);
    setFetchedOptions(null);
    setFetchOptionsError(null);
    setFormError(null);
    setValues({
      name: instance.name,
      kind: instance.kind,
      baseUrl: instance.baseUrl,
      publicUrl: instance.publicUrl ?? '',
      apiKey: '',
      webhookSecret: '',
      clearApiKey: false,
      clearWebhookSecret: false,
      enabled: instance.enabled,
      isDefault: instance.isDefault,
      is4k: instance.is4k ?? false,
      isAdult: instance.isAdult ?? false,
      defaultRootFolder: instance.defaultRootFolder ?? '',
      defaultQualityProfileId:
        instance.defaultQualityProfileId !== undefined
          ? String(instance.defaultQualityProfileId)
          : '',
      defaultScryerQualityProfileId: instance.defaultScryerQualityProfileId ?? '',
      defaultScryerLibraryId: instance.defaultScryerLibraryId ?? '',
      defaultTags: (instance.defaultTags ?? []).join(', '),
    });
    setFormOpen(true);
  };

  async function handleFetchOptions() {
    if (!editing) {
      return;
    }
    const targetId = editing.id;
    setFetchingOptions(true);
    setFetchOptionsError(null);
    try {
      const options = await apiFetch<InstanceOptions>(
        `/api/v1/instances/${encodeURIComponent(targetId)}/options`,
      );
      if (activeEditingIdRef.current === targetId) {
        setFetchedOptions(options);
      }
    } catch (error) {
      if (activeEditingIdRef.current === targetId) {
        setFetchOptionsError(
          error instanceof ApiError ? error.message : 'Unable to fetch instance options.',
        );
      }
    } finally {
      if (activeEditingIdRef.current === targetId) {
        setFetchingOptions(false);
      }
    }
  }

  const originChanged = Boolean(
    editing &&
      extractOrigin(editing.baseUrl) !== null &&
      extractOrigin(values.baseUrl) !== null &&
      extractOrigin(editing.baseUrl) !== extractOrigin(values.baseUrl),
  );

  const saveMutation = useMutation({
    mutationFn: ({
      target,
      snapshot,
    }: {
      target: ServiceInstance | null;
      snapshot: InstanceFormValues;
    }) => {
      const trimmedPublicUrl = snapshot.publicUrl.trim();
      if (target) {
        const parsedTags = parseTagsCsv(snapshot.defaultTags);
        const payload: ServiceInstanceUpdateInput = {
          name: snapshot.name.trim(),
          baseUrl: snapshot.baseUrl.trim(),
          enabled: snapshot.enabled,
          isDefault: snapshot.isDefault,
          is4k: snapshot.is4k,
          isAdult: snapshot.isAdult,
        };
        if (snapshot.kind === 'scryer') {
          const trimmedLib = snapshot.defaultScryerLibraryId.trim();
          const trimmedQp = snapshot.defaultScryerQualityProfileId.trim();
          if (trimmedLib.length > 0) {
            payload.defaultScryerLibraryId = trimmedLib;
          } else if (target.defaultScryerLibraryId) {
            payload.clearDefaultScryerLibraryId = true;
          }
          if (trimmedQp.length > 0) {
            payload.defaultScryerQualityProfileId = trimmedQp;
          } else if (target.defaultScryerQualityProfileId) {
            payload.clearDefaultScryerQualityProfileId = true;
          }
          payload.defaultTags = parsedTags;
        } else if (
          snapshot.kind === 'radarr' ||
          snapshot.kind === 'sonarr' ||
          snapshot.kind === 'whisparr'
        ) {
          const trimmedRoot = snapshot.defaultRootFolder.trim();
          const trimmedQp = snapshot.defaultQualityProfileId.trim();
          if (trimmedRoot.length > 0) {
            payload.defaultRootFolder = trimmedRoot;
          } else if (target.defaultRootFolder) {
            payload.clearDefaultRootFolder = true;
          }
          if (trimmedQp.length > 0) {
            const parsedQp = parsePositiveQualityProfileId(trimmedQp);
            if (parsedQp === null) {
              throw new Error('Default Quality Profile ID must be a positive integer.');
            }
            payload.defaultQualityProfileId = parsedQp;
          } else if (target.defaultQualityProfileId !== undefined) {
            payload.clearDefaultQualityProfileId = true;
          }
          payload.defaultTags = parsedTags;
        }
        if (trimmedPublicUrl.length > 0) {
          payload.publicUrl = trimmedPublicUrl;
        } else if (target.publicUrl) {
          payload.clearPublicUrl = true;
        }
        if (snapshot.clearApiKey) {
          payload.clearApiKey = true;
        } else if (snapshot.apiKey.trim().length > 0) {
          payload.apiKey = snapshot.apiKey.trim();
        }
        if (snapshot.clearWebhookSecret) {
          payload.clearWebhookSecret = true;
        } else if (snapshot.webhookSecret.trim().length > 0) {
          payload.webhookSecret = snapshot.webhookSecret.trim();
        }
        return apiFetch<ServiceInstance>(`/api/v1/instances/${encodeURIComponent(target.id)}`, {
          method: 'PATCH',
          body: JSON.stringify(payload),
        });
      }

      const payload: ServiceInstanceInput = {
        name: snapshot.name.trim(),
        kind: snapshot.kind,
        baseUrl: snapshot.baseUrl.trim(),
        enabled: snapshot.enabled,
        isDefault: snapshot.isDefault,
        is4k: snapshot.is4k,
        isAdult: snapshot.isAdult,
      };
      if (trimmedPublicUrl.length > 0) {
        payload.publicUrl = trimmedPublicUrl;
      }
      if (snapshot.apiKey.trim().length > 0) {
        payload.apiKey = snapshot.apiKey.trim();
      }
      if (snapshot.webhookSecret.trim().length > 0) {
        payload.webhookSecret = snapshot.webhookSecret.trim();
      }
      return apiFetch<ServiceInstance>('/api/v1/instances', {
        method: 'POST',
        body: JSON.stringify(payload),
      });
    },
    onSuccess: async (_data, variables) => {
      const submittedTargetId = variables.target?.id ?? null;
      pushToast(variables.target ? 'Instance updated' : 'Instance added', 'success');
      if (activeEditingIdRef.current === submittedTargetId) {
        resetForm();
      }
      await invalidateInstanceDependentQueries(queryClient);
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Unable to save instance', 'error');
    },
  });

  const deleteMutation = useMutation({
    mutationFn: (id: string) =>
      apiFetch(`/api/v1/instances/${encodeURIComponent(id)}`, { method: 'DELETE' }),
    onSuccess: async (_data, deletedId) => {
      setDeleteTarget(null);
      if (activeEditingIdRef.current === deletedId) {
        resetForm();
      }
      setLiveResults((previous) => {
        if (!(deletedId in previous)) {
          return previous;
        }
        const next = { ...previous };
        delete next[deletedId];
        return next;
      });
      pushToast('Instance removed', 'success');
      await invalidateInstanceDependentQueries(queryClient);
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Unable to remove instance', 'error');
    },
  });

  const syncMediaServersMutation = useMutation({
    mutationFn: () => apiFetch<LibrarySyncSummary>('/api/v1/library/sync', { method: 'POST' }),
    onSuccess: async (result) => {
      const syncedCount = typeof result?.synced === 'number' ? result.synced : 0;
      const failedInstances = Array.isArray(result?.instances)
        ? result.instances.filter((entry) => !entry.ok)
        : [];
      const itemLabel = syncedCount === 1 ? 'item' : 'items';
      if (failedInstances.length > 0) {
        pushToast(
          `Synced ${syncedCount} ${itemLabel} (${failedInstances.length} failed)`,
          'error',
        );
      } else {
        pushToast(`Synced ${syncedCount} ${itemLabel}`, 'success');
      }
      await Promise.all([
        queryClient.invalidateQueries({ queryKey: ['discover'] }),
        queryClient.invalidateQueries({ queryKey: ['catalog-browse'] }),
        queryClient.invalidateQueries({ queryKey: ['search'] }),
        queryClient.invalidateQueries({ queryKey: ['media-detail'] }),
        queryClient.invalidateQueries({ queryKey: ['requests'] }),
      ]);
    },
    onError: (error) => {
      pushToast(
        error instanceof ApiError ? error.message : 'Media server sync failed',
        'error',
      );
    },
  });

  async function runSingleTest(instance: ServiceInstance): Promise<{ ok: boolean; message: string }> {
    setTestingIds((previous) => {
      const next = new Set(previous);
      next.add(instance.id);
      return next;
    });
    try {
      const result = await apiFetch<InstanceTestResult>(
        `/api/v1/instances/${encodeURIComponent(instance.id)}/test`,
        { method: 'POST' },
      );
      const outcome = { ok: result.ok, message: result.message };
      setLiveResults((previous) => ({
        ...previous,
        [instance.id]: outcome,
      }));
      return outcome;
    } catch (error) {
      const message = error instanceof ApiError ? error.message : 'Connection test failed';
      const outcome = { ok: false, message };
      setLiveResults((previous) => ({
        ...previous,
        [instance.id]: outcome,
      }));
      return outcome;
    } finally {
      setTestingIds((previous) => {
        const next = new Set(previous);
        next.delete(instance.id);
        return next;
      });
    }
  }

  async function handleTestOne(instance: ServiceInstance) {
    const outcome = await runSingleTest(instance);
    const tone = outcome.ok ? (instance.kind === 'scryer' ? 'info' : 'success') : 'error';
    pushToast(formatInstanceTestMessage(instance, outcome.ok, outcome.message), tone);
    await queryClient.invalidateQueries({ queryKey: ['admin-instances'] });
  }

  async function handleTestAll() {
    const targets = instances.filter((instance) => instance.enabled);
    if (targets.length === 0) {
      return;
    }
    setTestingAll(true);
    setTestAllSummary(null);
    const outcomes = await Promise.all(targets.map((instance) => runSingleTest(instance)));
    const passed = outcomes.filter((outcome) => outcome.ok).length;
    const failed = outcomes.length - passed;
    setTestAllSummary({ total: outcomes.length, passed, failed });
    setTestingAll(false);
    pushToast(
      `Tested ${outcomes.length}: ${passed} passed, ${failed} failed`,
      failed === 0 ? 'success' : 'error',
    );
    await queryClient.invalidateQueries({ queryKey: ['admin-instances'] });
  }

  const instances = useMemo(
    () => (Array.isArray(instancesQuery.data?.items) ? instancesQuery.data.items : []),
    [instancesQuery.data],
  );

  const filteredInstances = useMemo(() => {
    const normalized = debouncedSearch.trim().toLowerCase();
    if (!normalized) {
      return instances;
    }
    return instances.filter((instance) =>
      [instance.name, instance.kind, instance.baseUrl].join(' ').toLowerCase().includes(normalized),
    );
  }, [instances, debouncedSearch]);

  const acquisitionInstances = useMemo(
    () => filteredInstances.filter((instance) => !MEDIA_SERVER_KINDS.has(instance.kind)),
    [filteredInstances],
  );
  const mediaServerInstances = useMemo(
    () => filteredInstances.filter((instance) => MEDIA_SERVER_KINDS.has(instance.kind)),
    [filteredInstances],
  );

  const enabledCount = instances.filter((instance) => instance.enabled).length;
  const hasEnabledMediaServer = instances.some(
    (instance) => instance.enabled && MEDIA_SERVER_KINDS.has(instance.kind),
  );

  return (
    <div className="space-y-6">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
        <div className="relative flex-1 sm:max-w-sm">
          <Search
            className="pointer-events-none absolute top-1/2 left-3 h-4 w-4 -translate-y-1/2 text-slate-500"
            aria-hidden="true"
          />
          <input
            type="search"
            value={searchInput}
            onChange={(event) => setSearchInput(event.target.value)}
            placeholder="Search instances…"
            aria-label="Search instances"
            className="w-full rounded-xl border border-slate-700 bg-[#141c2f] py-2 pr-8 pl-9 text-sm text-white placeholder-slate-400 transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
          />
          {searchInput ? (
            <button
              type="button"
              onClick={() => setSearchInput('')}
              aria-label="Clear instance search"
              className="absolute top-1/2 right-2 -translate-y-1/2 rounded p-1 text-slate-400 hover:text-white"
            >
              <X className="h-3.5 w-3.5" aria-hidden="true" />
            </button>
          ) : null}
        </div>

        <div className="flex flex-wrap items-center gap-2.5">
          {enabledCount > 0 ? (
            <button
              type="button"
              disabled={testingAll || testingIds.size > 0}
              onClick={() => void handleTestAll()}
              className="inline-flex items-center gap-1.5 rounded-xl border border-slate-700 bg-[#141c2f] px-3.5 py-2 text-sm font-medium text-slate-200 transition hover:bg-slate-800 disabled:opacity-50"
            >
              {testingAll ? (
                <Loader2 className="h-4 w-4 animate-spin text-sky-300" aria-hidden="true" />
              ) : (
                <PlugZap className="h-4 w-4 text-sky-300" aria-hidden="true" />
              )}
              Test All
            </button>
          ) : null}
          <button
            type="button"
            onClick={openCreateModal}
            className="inline-flex items-center gap-1.5 rounded-xl bg-sky-600 px-4 py-2 text-sm font-semibold text-white transition hover:bg-sky-500"
          >
            <Plus className="h-4 w-4" aria-hidden="true" />
            Add Instance
          </button>
        </div>
      </div>

      {testAllSummary ? (
        <div
          role="status"
          className={`flex flex-wrap items-center justify-between gap-2 rounded-xl border px-4 py-2.5 text-sm ${
            testAllSummary.failed === 0
              ? 'border-emerald-500/40 bg-emerald-950/30 text-emerald-100'
              : 'border-amber-500/40 bg-amber-950/30 text-amber-100'
          }`}
        >
          <span>
            Tested {testAllSummary.total} {testAllSummary.total === 1 ? 'instance' : 'instances'}:{' '}
            <strong>{testAllSummary.passed} passed</strong>,{' '}
            <strong>{testAllSummary.failed} failed</strong>
          </span>
          <button
            type="button"
            onClick={() => setTestAllSummary(null)}
            aria-label="Dismiss test summary"
            className="rounded p-1 opacity-75 hover:opacity-100"
          >
            <X className="h-4 w-4" aria-hidden="true" />
          </button>
        </div>
      ) : null}

      {instancesQuery.isLoading ? (
        <LoadingState label="Loading instances…" className="py-12" />
      ) : instancesQuery.isError ? (
        <QueryErrorBanner
          error={instancesQuery.error}
          fallbackMessage="Unable to load service instances."
          onRetry={() => void instancesQuery.refetch()}
        />
      ) : instances.length === 0 ? (
        <EmptyState
          icon={Server}
          title="No service instances configured"
          description="Add your *arr acquisition services and media servers to start fulfilling requests."
          action={
            <button
              type="button"
              onClick={openCreateModal}
              className="inline-flex items-center gap-1.5 rounded-xl bg-sky-600 px-4 py-2 text-sm font-semibold text-white transition hover:bg-sky-500"
            >
              <Plus className="h-4 w-4" aria-hidden="true" />
              Add Instance
            </button>
          }
        />
      ) : filteredInstances.length === 0 ? (
        <EmptyState
          icon={Server}
          title="No matching instances"
          description="Try another search query."
          action={
            <button
              type="button"
              onClick={() => setSearchInput('')}
              className="rounded-xl border border-slate-700 bg-slate-900/70 px-4 py-2 text-xs font-semibold text-slate-200 hover:bg-slate-800"
            >
              Clear search
            </button>
          }
        />
      ) : (
        <div className="space-y-6">
          {acquisitionInstances.length > 0 ? (
            <section className="space-y-3" aria-labelledby="instances-acquisition-heading">
              <div className="flex items-center gap-2">
                <h2
                  id="instances-acquisition-heading"
                  className="text-xs font-semibold uppercase tracking-wider text-slate-400"
                >
                  Acquisition
                </h2>
                <span className="rounded-full bg-slate-800 px-2 py-0.5 text-[11px] font-medium text-slate-300">
                  {acquisitionInstances.length}
                </span>
              </div>
              <div className="space-y-3">
                {acquisitionInstances.map((instance) => (
                  <InstanceCard
                    key={instance.id}
                    instance={instance}
                    testing={testingIds.has(instance.id)}
                    deleting={deleteMutation.isPending}
                    liveTestResult={liveResults[instance.id]}
                    onTest={() => void handleTestOne(instance)}
                    onEdit={() => loadForEdit(instance)}
                    onFocusApiKey={() => {
                      loadForEdit(instance);
                      requestAnimationFrame(() => apiKeyInput.current?.focus());
                    }}
                    onDelete={() => setDeleteTarget(instance)}
                  />
                ))}
              </div>
            </section>
          ) : null}

          {mediaServerInstances.length > 0 ? (
            <section className="space-y-3" aria-labelledby="instances-media-servers-heading">
              <div className="flex flex-wrap items-center justify-between gap-2">
                <div className="flex items-center gap-2">
                  <h2
                    id="instances-media-servers-heading"
                    className="text-xs font-semibold uppercase tracking-wider text-slate-400"
                  >
                    Media Servers
                  </h2>
                  <span className="rounded-full bg-slate-800 px-2 py-0.5 text-[11px] font-medium text-slate-300">
                    {mediaServerInstances.length}
                  </span>
                </div>
                <button
                  type="button"
                  disabled={!hasEnabledMediaServer || syncMediaServersMutation.isPending}
                  onClick={() => syncMediaServersMutation.mutate()}
                  className="inline-flex items-center gap-1.5 rounded-xl border border-slate-700 bg-[#141c2f] px-3 py-1.5 text-xs font-medium text-slate-200 transition hover:bg-slate-800 disabled:opacity-50"
                >
                  <RefreshCw
                    className={`h-3.5 w-3.5 text-emerald-300 ${syncMediaServersMutation.isPending ? 'animate-spin' : ''}`}
                    aria-hidden="true"
                  />
                  {syncMediaServersMutation.isPending ? 'Syncing…' : 'Sync Media Servers'}
                </button>
              </div>
              <div className="space-y-3">
                {mediaServerInstances.map((instance) => (
                  <InstanceCard
                    key={instance.id}
                    instance={instance}
                    testing={testingIds.has(instance.id)}
                    deleting={deleteMutation.isPending}
                    liveTestResult={liveResults[instance.id]}
                    onTest={() => void handleTestOne(instance)}
                    onEdit={() => loadForEdit(instance)}
                    onFocusApiKey={() => {
                      loadForEdit(instance);
                      requestAnimationFrame(() => apiKeyInput.current?.focus());
                    }}
                    onDelete={() => setDeleteTarget(instance)}
                  />
                ))}
              </div>
            </section>
          ) : null}
        </div>
      )}

      <ModalDialog
        open={formOpen}
        title={editing ? `Edit Instance: ${editing.name}` : 'Add Service Instance'}
        onClose={resetForm}
        dismissible={!saveMutation.isPending}
        maxWidthClass="max-w-2xl"
      >
        {formError ? (
          <p
            role="alert"
            className="mb-3 rounded-xl border border-rose-500/40 bg-rose-950/30 px-3 py-2 text-xs text-rose-200"
          >
            {formError}
          </p>
        ) : null}
        <InstanceForm
          editing={editing}
          values={values}
          originChanged={originChanged}
          isPending={saveMutation.isPending}
          apiKeyInputRef={apiKeyInput}
          fetchedOptions={fetchedOptions}
          fetchingOptions={fetchingOptions}
          fetchOptionsError={fetchOptionsError}
          onFetchOptions={() => void handleFetchOptions()}
          onChange={(patch) => {
            if ('defaultQualityProfileId' in patch || 'kind' in patch) {
              setFormError(null);
            }
            setValues((previous) => ({ ...previous, ...patch }));
          }}
          onCancelEdit={resetForm}
          onSubmit={() => {
            const supportsNumericQp =
              values.kind === 'radarr' ||
              values.kind === 'sonarr' ||
              values.kind === 'whisparr';
            if (
              supportsNumericQp &&
              values.defaultQualityProfileId.trim().length > 0 &&
              parsePositiveQualityProfileId(values.defaultQualityProfileId) === null
            ) {
              setFormError('Default Quality Profile ID must be a positive integer.');
              return;
            }
            setFormError(null);
            saveMutation.mutate({ target: editing, snapshot: values });
          }}
        />
      </ModalDialog>

      <ConfirmDialog
        open={deleteTarget !== null}
        title="Remove Instance"
        description={
          deleteTarget ? (
            <span>
              Remove <strong className="text-white">{deleteTarget.name}</strong>? Requests already
              dispatched will remain in history.
            </span>
          ) : null
        }
        confirmLabel="Remove"
        tone="danger"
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
