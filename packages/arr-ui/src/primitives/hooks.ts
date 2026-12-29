import { useCallback, useEffect, useMemo, useRef, useState } from 'react';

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

export interface DebouncedStateController<T> {
  value: T;
  debouncedValue: T;
  setValue: (next: T) => void;
  setImmediateValue: (next: T) => void;
}

export interface UseDebouncedStateOptions<T> {
  isEquivalent?: (debouncedValue: T, externalValue: T) => boolean;
}

export function useDebouncedState<T>(
  externalValue: T,
  delayMs: number,
  options?: UseDebouncedStateOptions<T>,
): DebouncedStateController<T> {
  const isEquivalent = options?.isEquivalent ?? Object.is;
  const [prevExternal, setPrevExternal] = useState<T>(externalValue);
  const [value, setValueState] = useState<T>(externalValue);
  const [debouncedValue, setDebouncedState] = useState<T>(externalValue);
  const [externalSyncCount, setExternalSyncCount] = useState(0);
  const timerRef = useRef<ReturnType<typeof setTimeout> | null>(null);

  const externalChanged = !Object.is(prevExternal, externalValue);
  const shouldSyncExternal =
    externalChanged && !isEquivalent(debouncedValue, externalValue);

  if (externalChanged) {
    setPrevExternal(externalValue);
    if (shouldSyncExternal) {
      setValueState(externalValue);
      setDebouncedState(externalValue);
      setExternalSyncCount((count) => count + 1);
    }
  }

  const effectiveValue = shouldSyncExternal ? externalValue : value;
  const effectiveDebouncedValue = shouldSyncExternal ? externalValue : debouncedValue;

  const clearTimer = useCallback(() => {
    if (timerRef.current !== null) {
      window.clearTimeout(timerRef.current);
      timerRef.current = null;
    }
  }, []);

  // Cleanup runs on unmount AND right before re-running after a genuine external sync.
  useEffect(() => clearTimer, [externalSyncCount, clearTimer]);

  const setValue = useCallback(
    (next: T) => {
      clearTimer();
      setValueState(next);
      if (delayMs <= 0) {
        setDebouncedState(next);
        return;
      }
      timerRef.current = window.setTimeout(() => {
        timerRef.current = null;
        setDebouncedState(next);
      }, delayMs);
    },
    [clearTimer, delayMs],
  );

  const setImmediateValue = useCallback(
    (next: T) => {
      clearTimer();
      setValueState(next);
      setDebouncedState(next);
    },
    [clearTimer],
  );

  return useMemo(
    () => ({
      value: effectiveValue,
      debouncedValue: effectiveDebouncedValue,
      setValue,
      setImmediateValue,
    }),
    [effectiveValue, effectiveDebouncedValue, setValue, setImmediateValue],
  );
}
