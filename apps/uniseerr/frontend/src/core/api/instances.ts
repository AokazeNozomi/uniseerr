import { apiFetch } from './client';
import type {
  InstanceOptions,
  InstanceTestResult,
  ServiceInstance,
  ServiceInstanceInput,
  ServiceInstanceUpdateInput,
} from './types';

export function listInstances(signal?: AbortSignal): Promise<{ items: ServiceInstance[] }> {
  return apiFetch<{ items: ServiceInstance[] }>('/api/v1/instances', { signal });
}

export function createInstance(payload: ServiceInstanceInput): Promise<ServiceInstance> {
  return apiFetch<ServiceInstance>('/api/v1/instances', {
    method: 'POST',
    body: JSON.stringify(payload),
  });
}

export function updateInstance(
  id: string,
  payload: ServiceInstanceUpdateInput,
): Promise<ServiceInstance> {
  return apiFetch<ServiceInstance>(`/api/v1/instances/${encodeURIComponent(id)}`, {
    method: 'PATCH',
    body: JSON.stringify(payload),
  });
}

export function deleteInstance(id: string): Promise<void> {
  return apiFetch<void>(`/api/v1/instances/${encodeURIComponent(id)}`, {
    method: 'DELETE',
  });
}

export function testInstance(id: string): Promise<InstanceTestResult> {
  return apiFetch<InstanceTestResult>(`/api/v1/instances/${encodeURIComponent(id)}/test`, {
    method: 'POST',
  });
}

export function getInstanceOptions(
  id: string,
  signal?: AbortSignal,
): Promise<InstanceOptions> {
  return apiFetch<InstanceOptions>(`/api/v1/instances/${encodeURIComponent(id)}/options`, {
    signal,
  });
}
