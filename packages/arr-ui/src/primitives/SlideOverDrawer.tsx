import { X } from 'lucide-react';
import { useId, useRef, type ReactNode } from 'react';
import { useDialogFocusTrap } from './Modal';

export interface SlideOverDrawerProps {
  open?: boolean;
  title: string;
  subtitle?: string;
  onClose: () => void;
  children: ReactNode;
  widthClass?: string;
  dismissible?: boolean;
  closeLabel?: string;
}

function SlideOverDrawerPanel({
  title,
  subtitle,
  onClose,
  children,
  widthClass = 'max-w-lg',
  dismissible = true,
  closeLabel = 'Close drawer',
}: Omit<SlideOverDrawerProps, 'open'>) {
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
            aria-label={closeLabel}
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

export function SlideOverDrawer({ open = true, ...props }: SlideOverDrawerProps) {
  if (!open) {
    return null;
  }
  return <SlideOverDrawerPanel {...props} />;
}
