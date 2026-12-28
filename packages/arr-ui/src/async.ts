import { useCallback, useEffect, useMemo, useRef, useState } from 'react';

export interface LatestRequestHandle {
  readonly id: number;
  readonly signal: AbortSignal;
  isCurrent: () => boolean;
}

export interface LatestRequestController {
  begin: () => LatestRequestHandle;
  cancel: () => void;
  isCurrent: (id: number) => boolean;
}

export function isAbortError(error: unknown): boolean {
  return (
    (error instanceof DOMException && error.name === 'AbortError') ||
    (error instanceof Error && error.name === 'AbortError')
  );
}

export function useLatestRequest(): LatestRequestController {
  const sequenceRef = useRef(0);
  const abortControllerRef = useRef<AbortController | null>(null);

  const cancel = useCallback(() => {
    sequenceRef.current += 1;
    abortControllerRef.current?.abort();
    abortControllerRef.current = null;
  }, []);

  const begin = useCallback((): LatestRequestHandle => {
    sequenceRef.current += 1;
    const id = sequenceRef.current;
    abortControllerRef.current?.abort();
    const controller = new AbortController();
    abortControllerRef.current = controller;
    return {
      id,
      signal: controller.signal,
      isCurrent: () => sequenceRef.current === id,
    };
  }, []);

  const isCurrent = useCallback((id: number) => sequenceRef.current === id, []);

  useEffect(() => cancel, [cancel]);

  return useMemo(() => ({ begin, cancel, isCurrent }), [begin, cancel, isCurrent]);
}

export interface BusyIdsController {
  busyIds: ReadonlySet<string>;
  addBusyId: (id: string) => void;
  removeBusyId: (id: string) => void;
  isBusy: (id: string) => boolean;
}

export function useBusyIds(): BusyIdsController {
  const [busyIds, setBusyIds] = useState<ReadonlySet<string>>(() => new Set());

  const addBusyId = useCallback((id: string) => {
    setBusyIds((current) => {
      if (current.has(id)) return current;
      const next = new Set(current);
      next.add(id);
      return next;
    });
  }, []);

  const removeBusyId = useCallback((id: string) => {
    setBusyIds((current) => {
      if (!current.has(id)) return current;
      const next = new Set(current);
      next.delete(id);
      return next;
    });
  }, []);

  const isBusy = useCallback((id: string) => busyIds.has(id), [busyIds]);

  return useMemo(
    () => ({ busyIds, addBusyId, removeBusyId, isBusy }),
    [busyIds, addBusyId, removeBusyId, isBusy],
  );
}

export function useDebouncedValue<T>(value: T, delayMs: number): T {
  const [debounced, setDebounced] = useState<T>(value);

  useEffect(() => {
    const timer = window.setTimeout(() => {
      setDebounced(value);
    }, delayMs);
    return () => {
      window.clearTimeout(timer);
    };
  }, [value, delayMs]);

  return debounced;
}
