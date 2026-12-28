import {
  createContext,
  useCallback,
  useContext,
  useEffect,
  useMemo,
  useRef,
  useState,
  type ReactNode,
} from 'react';
import { AlertCircle, AlertTriangle, CheckCircle2, Info, X } from 'lucide-react';

export type ToastTone = 'success' | 'error' | 'info' | 'warning';

export interface ToastInput {
  tone?: ToastTone;
  message: string;
  durationMs?: number;
}

export interface ToastItem {
  id: string;
  tone: ToastTone;
  message: string;
}

export interface ToastController {
  pushToast: (input: ToastInput) => string;
  dismissToast: (id: string) => void;
  success: (message: string, durationMs?: number) => string;
  error: (message: string, durationMs?: number) => string;
  info: (message: string, durationMs?: number) => string;
  warning: (message: string, durationMs?: number) => string;
}

const NOOP_TOAST_CONTROLLER: ToastController = {
  pushToast: () => '',
  dismissToast: () => {},
  success: () => '',
  error: () => '',
  info: () => '',
  warning: () => '',
};

const ToastContext = createContext<ToastController | null>(null);

const TOAST_STYLES: Record<ToastTone, string> = {
  success: 'border-emerald-500/40 bg-[#0F1B18] text-emerald-100',
  error: 'border-rose-500/40 bg-[#1D1216] text-rose-100',
  warning: 'border-amber-500/40 bg-[#1C170E] text-amber-100',
  info: 'border-sky-500/40 bg-[#0E1822] text-sky-100',
};

function ToastIcon({ tone }: { tone: ToastTone }) {
  switch (tone) {
    case 'success':
      return <CheckCircle2 className="h-4 w-4 shrink-0 text-emerald-400" />;
    case 'error':
      return <AlertCircle className="h-4 w-4 shrink-0 text-rose-400" />;
    case 'warning':
      return <AlertTriangle className="h-4 w-4 shrink-0 text-amber-400" />;
    case 'info':
    default:
      return <Info className="h-4 w-4 shrink-0 text-sky-400" />;
  }
}

export function ToastProvider({
  children,
  defaultDurationMs = 4000,
}: {
  children: ReactNode;
  defaultDurationMs?: number;
}) {
  const [toasts, setToasts] = useState<ToastItem[]>([]);
  const sequenceRef = useRef(0);
  const timersRef = useRef<Map<string, ReturnType<typeof setTimeout>>>(new Map());

  const dismissToast = useCallback((id: string) => {
    const timer = timersRef.current.get(id);
    if (timer !== undefined) {
      window.clearTimeout(timer);
      timersRef.current.delete(id);
    }
    setToasts((current) => current.filter((item) => item.id !== id));
  }, []);

  const pushToast = useCallback(
    ({ tone = 'info', message, durationMs }: ToastInput): string => {
      sequenceRef.current += 1;
      const id = `toast-${sequenceRef.current}`;
      setToasts((current) => [...current.slice(-4), { id, tone, message }]);
      const ttl = durationMs ?? defaultDurationMs;
      if (ttl > 0) {
        const timer = window.setTimeout(() => {
          timersRef.current.delete(id);
          setToasts((current) => current.filter((item) => item.id !== id));
        }, ttl);
        timersRef.current.set(id, timer);
      }
      return id;
    },
    [defaultDurationMs],
  );

  useEffect(() => {
    const timers = timersRef.current;
    return () => {
      for (const timer of timers.values()) {
        window.clearTimeout(timer);
      }
      timers.clear();
    };
  }, []);

  const controller = useMemo<ToastController>(
    () => ({
      pushToast,
      dismissToast,
      success: (message, durationMs) => pushToast({ tone: 'success', message, durationMs }),
      error: (message, durationMs) => pushToast({ tone: 'error', message, durationMs }),
      info: (message, durationMs) => pushToast({ tone: 'info', message, durationMs }),
      warning: (message, durationMs) => pushToast({ tone: 'warning', message, durationMs }),
    }),
    [dismissToast, pushToast],
  );

  return (
    <ToastContext.Provider value={controller}>
      {children}
      {toasts.length > 0 ? (
        <div
          aria-live="polite"
          className="pointer-events-none fixed right-4 bottom-4 z-[70] flex w-full max-w-sm flex-col gap-2"
        >
          {toasts.map((toast) => (
            <div
              key={toast.id}
              role={toast.tone === 'error' ? 'alert' : 'status'}
              className={`pointer-events-auto flex items-start gap-2.5 rounded-lg border px-3.5 py-2.5 text-sm shadow-xl ${TOAST_STYLES[toast.tone]}`}
            >
              <div className="mt-0.5">
                <ToastIcon tone={toast.tone} />
              </div>
              <p className="min-w-0 flex-1 leading-snug">{toast.message}</p>
              <button
                type="button"
                onClick={() => dismissToast(toast.id)}
                aria-label="Dismiss notification"
                className="rounded p-0.5 text-slate-400 transition hover:bg-white/10 hover:text-white"
              >
                <X className="h-3.5 w-3.5" />
              </button>
            </div>
          ))}
        </div>
      ) : null}
    </ToastContext.Provider>
  );
}

export function useToast(): ToastController {
  return useContext(ToastContext) ?? NOOP_TOAST_CONTROLLER;
}
