import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { useRef, useState } from 'react';
import { apiFetch, ApiError } from '../../core/api/client';
import type {
  InstanceTestResult,
  ServiceInstance,
  ServiceInstanceInput,
  ServiceInstanceUpdateInput,
} from '../../core/api/types';
import { useToast } from '../../core/ui/ToastProvider';
import { formatInstanceTestMessage, InstanceCard } from './InstanceCard';
import {
  extractOrigin,
  InstanceForm,
  type InstanceFormValues,
} from './InstanceForm';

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
  isAdult: false,
};

export function InstancesSection() {
  const queryClient = useQueryClient();
  const { pushToast } = useToast();

  const [editing, setEditing] = useState<ServiceInstance | null>(null);
  const [values, setValues] = useState<InstanceFormValues>(EMPTY_FORM);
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
  };

  const loadForEdit = (instance: ServiceInstance) => {
    activeEditingIdRef.current = instance.id;
    setEditing(instance);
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
      isAdult: instance.isAdult ?? false,
    });
  };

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
        const payload: ServiceInstanceUpdateInput = {
          name: snapshot.name.trim(),
          baseUrl: snapshot.baseUrl.trim(),
          enabled: snapshot.enabled,
          isDefault: snapshot.isDefault,
          isAdult: snapshot.isAdult,
        };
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
      await Promise.all([
        queryClient.invalidateQueries({ queryKey: ['admin-instances'] }),
        queryClient.invalidateQueries({ queryKey: ['discover'] }),
        queryClient.invalidateQueries({ queryKey: ['library'] }),
        queryClient.invalidateQueries({ queryKey: ['requests'] }),
      ]);
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Unable to save instance', 'error');
    },
  });

  const testMutation = useMutation({
    mutationFn: ({ id }: ServiceInstance) =>
      apiFetch<InstanceTestResult>(`/api/v1/instances/${encodeURIComponent(id)}/test`, {
        method: 'POST',
      }),
    onSuccess: async (result, instance) => {
      const tone = instance.kind === 'scryer' ? 'info' : 'success';
      pushToast(
        formatInstanceTestMessage(instance, result.ok, result.message),
        result.ok ? tone : 'error',
      );
      await queryClient.invalidateQueries({ queryKey: ['admin-instances'] });
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Connection test failed', 'error');
    },
  });

  const deleteMutation = useMutation({
    mutationFn: (id: string) =>
      apiFetch(`/api/v1/instances/${encodeURIComponent(id)}`, { method: 'DELETE' }),
    onSuccess: async (_data, deletedId) => {
      if (activeEditingIdRef.current === deletedId) {
        resetForm();
      }
      pushToast('Instance removed', 'success');
      await Promise.all([
        queryClient.invalidateQueries({ queryKey: ['admin-instances'] }),
        queryClient.invalidateQueries({ queryKey: ['discover'] }),
        queryClient.invalidateQueries({ queryKey: ['library'] }),
        queryClient.invalidateQueries({ queryKey: ['requests'] }),
      ]);
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Unable to remove instance', 'error');
    },
  });

  const instances = instancesQuery.data?.items ?? [];

  return (
    <div className="space-y-6">
      <InstanceForm
        editing={editing}
        values={values}
        originChanged={originChanged}
        isPending={saveMutation.isPending}
        apiKeyInputRef={apiKeyInput}
        onChange={(patch) => setValues((previous) => ({ ...previous, ...patch }))}
        onCancelEdit={resetForm}
        onSubmit={() => saveMutation.mutate({ target: editing, snapshot: values })}
      />

      <div className="space-y-3">
        {instances.map((instance) => (
          <InstanceCard
            key={instance.id}
            instance={instance}
            testing={testMutation.isPending}
            deleting={deleteMutation.isPending}
            onTest={() => testMutation.mutate(instance)}
            onEdit={() => loadForEdit(instance)}
            onFocusApiKey={() => {
              loadForEdit(instance);
              requestAnimationFrame(() => apiKeyInput.current?.focus());
            }}
            onDelete={() => deleteMutation.mutate(instance.id)}
          />
        ))}
      </div>
    </div>
  );
}
