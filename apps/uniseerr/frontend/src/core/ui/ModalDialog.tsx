import { X } from 'lucide-react';
import { useEffect } from 'react';

const overlayDialogStack: symbol[] = [];

export function pushOverlayDialog(): symbol {
  const token = Symbol('overlay-dialog');
  overlayDialogStack.push(token);
  return token;
}

export function popOverlayDialog(token: symbol): void {
  const index = overlayDialogStack.lastIndexOf(token);
  if (index !== -1) {
    overlayDialogStack.splice(index, 1);
  }
}

export function isTopOverlayDialog(token: symbol): boolean {
  return overlayDialogStack[overlayDialogStack.length - 1] === token;
}

export function ModalDialog({
  open,
  title,
  subtitle,
  onClose,
  dismissible = true,
  maxWidthClass = 'max-w-3xl',
  children,
}: {
  title: string;
  open: boolean;
  subtitle?: string;
  onClose: () => void;
  dismissible?: boolean;
  maxWidthClass?: string;
  children: React.ReactNode;
}) {
  useEffect(() => {
    if (!open) {
      return;
    }
    const token = pushOverlayDialog();
    function handleKeyDown(event: KeyboardEvent) {
      if (event.key === 'Escape' && dismissible && isTopOverlayDialog(token)) {
        onClose();
      }
    }
    window.addEventListener('keydown', handleKeyDown);
    return () => {
      window.removeEventListener('keydown', handleKeyDown);
      popOverlayDialog(token);
    };
  }, [open, dismissible, onClose]);

  if (!open) {
    return null;
  }

  return (
    <div
      className="fixed inset-0 z-50 flex items-center justify-center bg-slate-950/80 p-4 backdrop-blur-sm"
      role="dialog"
      aria-modal="true"
      aria-label={title}
      onClick={(event) => {
        if (dismissible && event.target === event.currentTarget) {
          onClose();
        }
      }}
    >
      <div
        className={`relative flex max-h-[90vh] w-full flex-col overflow-hidden rounded-2xl border border-slate-700/70 bg-[#141c2f] shadow-2xl ${maxWidthClass}`}
      >
        <div className="flex items-start justify-between gap-4 border-b border-slate-700/60 px-6 py-4">
          <div className="min-w-0">
            <h2 className="truncate text-lg font-semibold text-white">{title}</h2>
            {subtitle ? <p className="mt-0.5 text-xs text-slate-400">{subtitle}</p> : null}
          </div>
          {dismissible ? (
            <button
              type="button"
              onClick={onClose}
              aria-label="Close dialog"
              className="rounded-lg p-1.5 text-slate-400 transition hover:bg-slate-800 hover:text-white focus:outline-none focus-visible:ring-2 focus-visible:ring-sky-400"
            >
              <X className="h-5 w-5" />
            </button>
          ) : null}
        </div>
        <div className="scrollbar-thin overflow-y-auto p-6">{children}</div>
      </div>
    </div>
  );
}
