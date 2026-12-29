import { X } from 'lucide-react';
import { useEffect, useId, useRef, type ReactNode, type RefObject } from 'react';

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

export const activeDialogStack: symbol[] = [];

export function useDialogFocusTrap({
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

export type ModalSize = 'sm' | 'md' | 'lg' | 'xl' | '2xl' | '3xl';

const MODAL_SIZE_CLASSES: Record<ModalSize, string> = {
  sm: 'max-w-sm',
  md: 'max-w-md',
  lg: 'max-w-lg',
  xl: 'max-w-xl',
  '2xl': 'max-w-2xl',
  '3xl': 'max-w-3xl',
};

export interface ModalProps {
  open?: boolean;
  title: string;
  subtitle?: string;
  onClose: () => void;
  children: ReactNode;
  maxWidthClass?: string;
  size?: ModalSize;
  dismissible?: boolean;
  closeLabel?: string;
}

function ModalPanel({
  title,
  subtitle,
  onClose,
  children,
  maxWidthClass,
  size = '3xl',
  dismissible = true,
  closeLabel = 'Close modal',
}: Omit<ModalProps, 'open'>) {
  const titleId = useId();
  const backdropMouseDownRef = useRef(false);
  const panelRef = useRef<HTMLDivElement | null>(null);
  const resolvedMaxWidth = maxWidthClass ?? MODAL_SIZE_CLASSES[size];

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
        className={`flex max-h-[90vh] w-full ${resolvedMaxWidth} flex-col overflow-hidden rounded-xl border border-[#232B40] bg-[#111520] shadow-2xl focus:outline-none`}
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
            aria-label={closeLabel}
            className="rounded-lg p-1.5 text-slate-400 transition hover:bg-slate-800 hover:text-white focus:outline-none focus-visible:ring-2 focus-visible:ring-[var(--arr-accent-ring)] disabled:cursor-not-allowed disabled:opacity-40"
          >
            <X className="h-5 w-5" />
          </button>
        </div>
        <div className="overflow-y-auto p-5">{children}</div>
      </div>
    </div>
  );
}

export function Modal({ open = true, ...props }: ModalProps) {
  if (!open) {
    return null;
  }
  return <ModalPanel {...props} />;
}
