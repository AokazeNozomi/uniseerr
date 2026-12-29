import { useCallback, useEffect, useMemo, useState } from 'react';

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
    if (delayMs <= 0) {
      setDebounced(value);
      return;
    }
    const timer = window.setTimeout(() => {
      setDebounced(value);
    }, delayMs);
    return () => {
      window.clearTimeout(timer);
    };
  }, [value, delayMs]);

  return debounced;
}
