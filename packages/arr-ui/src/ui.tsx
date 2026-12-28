import { useEffect, useId, useRef, useState, type ReactNode, type RefObject } from 'react';
import { ChevronLeft, ChevronRight, X } from 'lucide-react';

export type AccentTheme = 'emerald' | 'amber';
export type BadgeTone = 'neutral' | 'sky' | 'emerald' | 'amber' | 'rose';

const BADGE_STYLES: Record<BadgeTone, string> = {
  neutral: 'border-slate-700/80 bg-slate-800/70 text-slate-300',
  sky: 'border-sky-500/40 bg-sky-500/15 text-sky-300',
  emerald: 'border-emerald-500/40 bg-emerald-500/15 text-emerald-300',
  amber: 'border-amber-500/40 bg-amber-500/15 text-amber-300',
  rose: 'border-rose-500/40 bg-rose-500/15 text-rose-300',
};

export function Badge({
  children,
  tone = 'neutral',
  className = '',
  title,
}: {
  children: ReactNode;
  tone?: BadgeTone;
  className?: string;
  title?: string;
}) {
  return (
    <span
      title={title}
      className={`inline-flex items-center gap-1 rounded-full border px-2 py-0.5 text-xs font-medium ${BADGE_STYLES[tone]} ${className}`}
    >
      {children}
    </span>
  );
}

export function ErrorBanner({ message }: { message: string }) {
  return (
    <div
      role="alert"
      className="rounded-lg border border-rose-500/40 bg-rose-500/10 px-4 py-3 text-sm text-rose-200"
    >
      {message}
    </div>
  );
}

export function NoticeBanner({ message }: { message: string }) {
  return (
    <div
      role="status"
      className="rounded-lg border border-emerald-500/35 bg-emerald-500/10 px-4 py-3 text-sm text-emerald-200"
    >
      {message}
    </div>
  );
}

const FOCUSABLE_SELECTOR = [
  'a[href]',
  'button:not([disabled])',
  'input:not([disabled]):not([type="hidden"])',
  'select:not([disabled])',
  'textarea:not([disabled])',
  '[tabindex]:not([tabindex="-1"])',
].join(', ');

function getFocusableElements(container: HTMLElement): HTMLElement[] {
  return Array.from(container.querySelectorAll<HTMLElement>(FOCUSABLE_SELECTOR)).filter(
    (element) =>
      element.getAttribute('aria-hidden') !== 'true' &&
      element.closest('[hidden], [inert]') === null,
  );
}

const activeDialogStack: symbol[] = [];

function useDialogFocusTrap({
  panelRef,
  onClose,
  dismissible,
  extraKeyHandler,
}: {
  panelRef: RefObject<HTMLDivElement | null>;
  onClose: () => void;
  dismissible: boolean;
  extraKeyHandler?: (event: KeyboardEvent) => void;
}) {
  const previousFocusRef = useRef<HTMLElement | null>(null);
  const dialogIdRef = useRef<symbol>(Symbol('arr-dialog'));
  const onCloseRef = useRef(onClose);
  const dismissibleRef = useRef(dismissible);
  const extraKeyHandlerRef = useRef(extraKeyHandler);

  useEffect(() => {
    onCloseRef.current = onClose;
  }, [onClose]);

  useEffect(() => {
    dismissibleRef.current = dismissible;
  }, [dismissible]);

  useEffect(() => {
    extraKeyHandlerRef.current = extraKeyHandler;
  }, [extraKeyHandler]);

  useEffect(() => {
    previousFocusRef.current =
      document.activeElement instanceof HTMLElement ? document.activeElement : null;
    const panel = panelRef.current;
    if (panel) {
      const focusable = getFocusableElements(panel);
      if (focusable.length > 0) {
        focusable[0].focus();
      } else {
        panel.focus();
      }
    }

    return () => {
      const previous = previousFocusRef.current;
      if (previous && previous.isConnected) {
        previous.focus();
      }
    };
  }, [panelRef]);

  useEffect(() => {
    const dialogId = dialogIdRef.current;
    activeDialogStack.push(dialogId);
    const onKeyDown = (event: KeyboardEvent) => {
      if (activeDialogStack[activeDialogStack.length - 1] !== dialogId) {
        return;
      }
      if (event.key === 'Escape') {
        if (dismissibleRef.current) {
          onCloseRef.current();
        }
        return;
      }
      extraKeyHandlerRef.current?.(event);
      if (event.defaultPrevented || event.key !== 'Tab') return;
      const panel = panelRef.current;
      if (!panel) return;
      const focusable = getFocusableElements(panel);
      if (focusable.length === 0) {
        event.preventDefault();
        panel.focus();
        return;
      }
      const first = focusable[0];
      const last = focusable[focusable.length - 1];
      const active = document.activeElement;
      if (event.shiftKey) {
        if (!panel.contains(active) || active === first || active === panel) {
          event.preventDefault();
          last.focus();
        }
      } else if (!panel.contains(active) || active === last || active === panel) {
        event.preventDefault();
        first.focus();
      }
    };
    window.addEventListener('keydown', onKeyDown);
    return () => {
      window.removeEventListener('keydown', onKeyDown);
      const index = activeDialogStack.lastIndexOf(dialogId);
      if (index !== -1) {
        activeDialogStack.splice(index, 1);
      }
    };
  }, [panelRef]);
}

export function Modal({
  title,
  subtitle,
  onClose,
  children,
  maxWidthClass = 'max-w-3xl',
  dismissible = true,
}: {
  title: string;
  subtitle?: string;
  onClose: () => void;
  children: ReactNode;
  maxWidthClass?: string;
  dismissible?: boolean;
}) {
  const titleId = useId();
  const backdropMouseDownRef = useRef(false);
  const panelRef = useRef<HTMLDivElement | null>(null);

  useDialogFocusTrap({ panelRef, onClose, dismissible });

  return (
    <div
      className="fixed inset-0 z-50 flex items-center justify-center bg-black/75 p-4 backdrop-blur-sm"
      role="dialog"
      aria-modal="true"
      aria-labelledby={titleId}
      onMouseDown={(event) => {
        backdropMouseDownRef.current = event.target === event.currentTarget;
      }}
      onMouseUp={(event) => {
        if (
          dismissible &&
          backdropMouseDownRef.current &&
          event.target === event.currentTarget
        ) {
          onClose();
        }
        backdropMouseDownRef.current = false;
      }}
    >
      <div
        ref={panelRef}
        tabIndex={-1}
        className={`flex max-h-[90vh] w-full ${maxWidthClass} flex-col overflow-hidden rounded-xl border border-[#232B40] bg-[#111520] shadow-2xl focus:outline-none`}
        onClick={(event) => event.stopPropagation()}
      >
        <div className="flex items-start justify-between gap-4 border-b border-[#1F2638] px-5 py-4">
          <div className="min-w-0">
            <h2 id={titleId} className="truncate text-lg font-semibold text-white">
              {title}
            </h2>
            {subtitle ? <p className="mt-0.5 truncate text-sm text-slate-400">{subtitle}</p> : null}
          </div>
          <button
            type="button"
            disabled={!dismissible}
            onClick={() => {
              if (dismissible) onClose();
            }}
            aria-label="Close modal"
            className="rounded-lg p-1.5 text-slate-400 transition hover:bg-slate-800 hover:text-white disabled:cursor-not-allowed disabled:opacity-40"
          >
            <X className="h-5 w-5" />
          </button>
        </div>
        <div className="overflow-y-auto p-5">{children}</div>
      </div>
    </div>
  );
}

export interface ConfirmDialogProps {
  title: string;
  description: ReactNode;
  confirmLabel?: string;
  cancelLabel?: string;
  tone?: 'danger' | 'accent' | 'neutral';
  busy?: boolean;
  onConfirm: () => void;
  onCancel: () => void;
}

export function ConfirmDialog({
  title,
  description,
  confirmLabel = 'Confirm',
  cancelLabel = 'Cancel',
  tone = 'danger',
  busy = false,
  onConfirm,
  onCancel,
}: ConfirmDialogProps) {
  const confirmButtonClass =
    tone === 'danger'
      ? 'bg-rose-600 text-white hover:bg-rose-500'
      : tone === 'accent'
        ? 'bg-[var(--arr-accent-btn-bg)] text-[var(--arr-accent-btn-fg)] hover:bg-[var(--arr-accent-btn-hover)]'
        : 'bg-slate-700 text-white hover:bg-slate-600';

  return (
    <Modal
      title={title}
      onClose={onCancel}
      dismissible={!busy}
      maxWidthClass="max-w-md"
    >
      <div className="space-y-5">
        <div className="text-sm text-slate-300">{description}</div>
        <div className="flex justify-end gap-2">
          <button
            type="button"
            disabled={busy}
            onClick={onCancel}
            className="rounded-lg border border-[#263049] bg-[#141926] px-4 py-2 text-sm font-medium text-slate-200 transition hover:bg-[#1C2336] disabled:opacity-50"
          >
            {cancelLabel}
          </button>
          <button
            type="button"
            disabled={busy}
            onClick={onConfirm}
            className={`rounded-lg px-4 py-2 text-sm font-semibold transition disabled:opacity-50 ${confirmButtonClass}`}
          >
            {confirmLabel}
          </button>
        </div>
      </div>
    </Modal>
  );
}

export interface ToggleSwitchProps {
  id?: string;
  label: string;
  description?: string;
  checked: boolean;
  disabled?: boolean;
  onChange: (checked: boolean) => void;
  className?: string;
}

export function ToggleSwitch({
  id,
  label,
  description,
  checked,
  disabled = false,
  onChange,
  className = '',
}: ToggleSwitchProps) {
  const generatedId = useId();
  const switchId = id ?? generatedId;
  const labelId = `${switchId}-label`;

  return (
    <div
      className={`flex items-center justify-between gap-4 rounded-lg border border-[#1F2638] bg-[#0B0D14] px-3.5 py-3 ${className}`}
    >
      <div className="min-w-0">
        <label
          id={labelId}
          htmlFor={switchId}
          className={`block text-sm font-medium text-slate-200 ${disabled ? 'opacity-60' : 'cursor-pointer'}`}
        >
          {label}
        </label>
        {description ? <p className="mt-0.5 text-xs text-slate-400">{description}</p> : null}
      </div>
      <button
        id={switchId}
        type="button"
        role="switch"
        aria-checked={checked}
        aria-labelledby={labelId}
        disabled={disabled}
        onClick={() => onChange(!checked)}
        className={`relative inline-flex h-6 w-11 shrink-0 items-center rounded-full border transition focus:outline-none focus:ring-2 focus:ring-[var(--arr-accent-ring)] disabled:cursor-not-allowed disabled:opacity-50 ${
          checked
            ? 'border-[var(--arr-accent-border)] bg-[var(--arr-accent-500)]'
            : 'border-[#2D3854] bg-[#1A2133]'
        }`}
      >
        <span
          className={`inline-block h-4 w-4 transform rounded-full bg-white shadow transition ${
            checked ? 'translate-x-6' : 'translate-x-1'
          }`}
        />
      </button>
    </div>
  );
}

export interface SlideOverDrawerProps {
  title: string;
  subtitle?: string;
  onClose: () => void;
  children: ReactNode;
  widthClass?: string;
  dismissible?: boolean;
}

export function SlideOverDrawer({
  title,
  subtitle,
  onClose,
  children,
  widthClass = 'max-w-lg',
  dismissible = true,
}: SlideOverDrawerProps) {
  const titleId = useId();
  const backdropMouseDownRef = useRef(false);
  const panelRef = useRef<HTMLDivElement | null>(null);

  useDialogFocusTrap({ panelRef, onClose, dismissible });

  return (
    <div
      className="fixed inset-0 z-50 flex justify-end bg-black/70 backdrop-blur-sm"
      role="dialog"
      aria-modal="true"
      aria-labelledby={titleId}
      onMouseDown={(event) => {
        backdropMouseDownRef.current = event.target === event.currentTarget;
      }}
      onMouseUp={(event) => {
        if (
          dismissible &&
          backdropMouseDownRef.current &&
          event.target === event.currentTarget
        ) {
          onClose();
        }
        backdropMouseDownRef.current = false;
      }}
    >
      <div
        ref={panelRef}
        tabIndex={-1}
        className={`flex h-full w-full ${widthClass} flex-col border-l border-[#232B40] bg-[#111520] shadow-2xl focus:outline-none`}
        onClick={(event) => event.stopPropagation()}
      >
        <div className="flex items-start justify-between gap-4 border-b border-[#1F2638] px-5 py-4">
          <div className="min-w-0">
            <h2 id={titleId} className="truncate text-lg font-semibold text-white">
              {title}
            </h2>
            {subtitle ? <p className="mt-0.5 truncate text-sm text-slate-400">{subtitle}</p> : null}
          </div>
          <button
            type="button"
            disabled={!dismissible}
            onClick={() => {
              if (dismissible) onClose();
            }}
            aria-label="Close drawer"
            className="rounded-lg p-1.5 text-slate-400 transition hover:bg-slate-800 hover:text-white disabled:cursor-not-allowed disabled:opacity-40"
          >
            <X className="h-5 w-5" />
          </button>
        </div>
        <div className="flex-1 overflow-y-auto p-5">{children}</div>
      </div>
    </div>
  );
}

export interface ImageLightboxProps {
  images: ReadonlyArray<{ src: string; alt?: string }>;
  initialIndex?: number;
  onClose: () => void;
}

export function ImageLightbox({
  images,
  initialIndex = 0,
  onClose,
}: ImageLightboxProps) {
  const safeInitial =
    images.length === 0 ? 0 : Math.min(Math.max(0, initialIndex), images.length - 1);
  const [index, setIndex] = useState(safeInitial);
  const panelRef = useRef<HTMLDivElement | null>(null);
  const hasMultiple = images.length > 1;
  const activeImage = images[index];

  useEffect(() => {
    setIndex(safeInitial);
  }, [safeInitial]);

  useDialogFocusTrap({
    panelRef,
    onClose,
    dismissible: true,
    extraKeyHandler: (event) => {
      if (!hasMultiple) return;
      if (event.key === 'ArrowLeft') {
        event.preventDefault();
        setIndex((current) => (current - 1 + images.length) % images.length);
      } else if (event.key === 'ArrowRight') {
        event.preventDefault();
        setIndex((current) => (current + 1) % images.length);
      }
    },
  });

  if (!activeImage) {
    return null;
  }

  return (
    <div
      className="fixed inset-0 z-[60] flex items-center justify-center bg-black/90 p-4 backdrop-blur-sm"
      role="dialog"
      aria-modal="true"
      aria-label={activeImage.alt ?? 'Image preview'}
      onClick={onClose}
    >
      <div
        ref={panelRef}
        tabIndex={-1}
        className="relative flex max-h-[92vh] max-w-[92vw] flex-col items-center gap-3 focus:outline-none"
        onClick={(event) => event.stopPropagation()}
      >
        <div className="flex w-full items-center justify-between gap-4">
          {hasMultiple ? (
            <span className="rounded-full bg-black/60 px-3 py-1 text-xs font-medium text-slate-200 tabular-nums">
              {index + 1} / {images.length}
            </span>
          ) : (
            <span />
          )}
          <button
            type="button"
            onClick={onClose}
            aria-label="Close image preview"
            className="rounded-lg bg-black/60 p-2 text-slate-200 transition hover:bg-slate-800 hover:text-white"
          >
            <X className="h-5 w-5" />
          </button>
        </div>

        <div className="relative flex items-center gap-3">
          {hasMultiple ? (
            <button
              type="button"
              onClick={() => setIndex((current) => (current - 1 + images.length) % images.length)}
              aria-label="Previous image"
              className="rounded-full bg-black/60 p-2 text-slate-200 transition hover:bg-slate-800 hover:text-white"
            >
              <ChevronLeft className="h-6 w-6" />
            </button>
          ) : null}

          <img
            src={activeImage.src}
            alt={activeImage.alt ?? 'Preview'}
            className="max-h-[82vh] max-w-[82vw] rounded-lg object-contain shadow-2xl"
          />

          {hasMultiple ? (
            <button
              type="button"
              onClick={() => setIndex((current) => (current + 1) % images.length)}
              aria-label="Next image"
              className="rounded-full bg-black/60 p-2 text-slate-200 transition hover:bg-slate-800 hover:text-white"
            >
              <ChevronRight className="h-6 w-6" />
            </button>
          ) : null}
        </div>
      </div>
    </div>
  );
}
