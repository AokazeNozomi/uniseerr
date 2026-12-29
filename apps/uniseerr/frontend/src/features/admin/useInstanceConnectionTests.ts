import { useQueryClient } from '@tanstack/react-query';
import { useToast } from '@uniseerr/arr-ui/primitives';
import { useState } from 'react';
import { ApiError } from '../../core/api/client';
import { testInstance } from '../../core/api/instances';
import { queryKeys } from '../../core/api/queryKeys';
import type { ServiceInstance } from '../../core/api/types';
import { formatInstanceTestMessage } from './InstanceCard';

export function useInstanceConnectionTests() {
  const queryClient = useQueryClient();
  const { pushToast } = useToast();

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

  async function runSingleTest(
    instance: ServiceInstance,
  ): Promise<{ ok: boolean; message: string }> {
    setTestingIds((previous) => {
      const next = new Set(previous);
      next.add(instance.id);
      return next;
    });
    try {
      const result = await testInstance(instance.id);
      const outcome = { ok: result.ok, message: result.message };
      setLiveResults((previous) => ({ ...previous, [instance.id]: outcome }));
      return outcome;
    } catch (error) {
      const message = error instanceof ApiError ? error.message : 'Connection test failed';
      const outcome = { ok: false, message };
      setLiveResults((previous) => ({ ...previous, [instance.id]: outcome }));
      return outcome;
    } finally {
      setTestingIds((previous) => {
        const next = new Set(previous);
        next.delete(instance.id);
        return next;
      });
    }
  }

  async function testOne(instance: ServiceInstance) {
    const outcome = await runSingleTest(instance);
    const tone = outcome.ok ? (instance.kind === 'scryer' ? 'info' : 'success') : 'error';
    pushToast(formatInstanceTestMessage(instance, outcome.ok, outcome.message), tone);
    await queryClient.invalidateQueries({ queryKey: queryKeys.adminInstances });
  }

  async function testAll(instances: ServiceInstance[]) {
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
    await queryClient.invalidateQueries({ queryKey: queryKeys.adminInstances });
  }

  function clearResult(instanceId: string) {
    setLiveResults((previous) => {
      if (!(instanceId in previous)) {
        return previous;
      }
      const next = { ...previous };
      delete next[instanceId];
      return next;
    });
  }

  return {
    testingIds,
    testingAll,
    liveResults,
    testAllSummary,
    testOne,
    testAll,
    clearResult,
    dismissSummary: () => setTestAllSummary(null),
  };
}
