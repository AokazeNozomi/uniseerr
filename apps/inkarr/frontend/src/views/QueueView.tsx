import { useCallback, useEffect, useRef } from 'react';
import {
  ArrQueueView,
  type ArrCreateRequestInput,
  type ArrMediaRequest,
  type ArrQueueJob,
} from '@uniseerr/arr-ui';
import { api } from '../api/client';

const TERMINAL_STATUSES = new Set([
  'cancelled',
  'canceled',
  'completed',
  'done',
  'error',
  'failed',
  'ready',
]);

export function isTerminalQueueStatus(status: string): boolean {
  return TERMINAL_STATUSES.has(status.trim().toLowerCase());
}

export interface QueueSummary {
  queueCount: number;
  queuedKeys: ReadonlySet<string>;
  activeWorkCodes: ReadonlySet<string>;
  unprefixedActiveWorkCodes: ReadonlySet<string>;
}

export function buildQueueSummary(
  jobs: readonly ArrQueueJob[],
  requests: readonly ArrMediaRequest[],
): QueueSummary {
  const activeJobs = jobs.filter((job) => !isTerminalQueueStatus(job.status));
  const activeRequests = requests.filter((request) => !isTerminalQueueStatus(request.status));
  const queuedKeys = new Set<string>();
  const activeWorkCodes = new Set<string>();
  const unprefixedActiveWorkCodes = new Set<string>();
  for (const job of activeJobs) {
    if (job.mediaKey) {
      queuedKeys.add(job.mediaKey);
      activeWorkCodes.add(job.mediaKey);
    }
  }
  for (const request of activeRequests) {
    if (request.workCode) {
      activeWorkCodes.add(request.workCode);
      if (request.workCode.includes(':')) {
        queuedKeys.add(request.workCode);
      } else {
        unprefixedActiveWorkCodes.add(request.workCode);
      }
    }
  }
  return {
    queueCount: activeJobs.length + activeRequests.length,
    queuedKeys,
    activeWorkCodes,
    unprefixedActiveWorkCodes,
  };
}

export interface QueueViewProps {
  username?: string | null;
  onQueueSummaryChange?: (summary: QueueSummary) => void;
}

export function QueueView({ username, onQueueSummaryChange }: QueueViewProps = {}) {
  const onQueueSummaryChangeRef = useRef(onQueueSummaryChange);
  const mountedRef = useRef(true);
  const jobsRef = useRef<ArrQueueJob[]>([]);
  const requestsRef = useRef<ArrMediaRequest[]>([]);
  const hasLoadedQueueRef = useRef(false);
  const hasLoadedRequestsRef = useRef(false);

  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
    };
  }, []);

  useEffect(() => {
    onQueueSummaryChangeRef.current = onQueueSummaryChange;
  }, [onQueueSummaryChange]);

  const emitSummary = useCallback(() => {
    if (!mountedRef.current || !hasLoadedQueueRef.current || !hasLoadedRequestsRef.current) {
      return;
    }
    onQueueSummaryChangeRef.current?.(buildQueueSummary(jobsRef.current, requestsRef.current));
  }, []);

  const getQueue = useCallback(async () => {
    const items = await api.getQueue();
    jobsRef.current = items;
    hasLoadedQueueRef.current = true;
    emitSummary();
    return items;
  }, [emitSummary]);

  const getRequests = useCallback(async () => {
    const items = await api.getRequests();
    requestsRef.current = items;
    hasLoadedRequestsRef.current = true;
    emitSummary();
    return items;
  }, [emitSummary]);

  const cancelRequest = useCallback(
    async (requestId: string) => {
      const updated = await api.cancelRequest(requestId);
      requestsRef.current = requestsRef.current.map((item) =>
        item.id === requestId ? updated : item,
      );
      emitSummary();
      return updated;
    },
    [emitSummary],
  );

  const createRequest = useCallback(
    async (input: ArrCreateRequestInput) => {
      const created = await api.createRequest(input);
      requestsRef.current = [created, ...requestsRef.current];
      emitSummary();
      return created;
    },
    [emitSummary],
  );

  return (
    <ArrQueueView
      username={username}
      searchPlaceholder="Search by manga title, author, volume, or RJ code…"
      grabLabel="Grab"
      getQueue={getQueue}
      getRequests={getRequests}
      cancelRequest={cancelRequest}
      searchReleases={api.searchReleases}
      createRequest={createRequest}
    />
  );
}
