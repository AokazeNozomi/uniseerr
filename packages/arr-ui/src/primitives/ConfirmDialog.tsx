import { Loader2 } from 'lucide-react';
import type { ReactNode } from 'react';
import { Modal } from './Modal';

export interface ConfirmDialogProps {
  open?: boolean;
  title: string;
  description: ReactNode;
  confirmLabel?: string;
  cancelLabel?: string;
  tone?: 'primary' | 'accent' | 'danger' | 'neutral';
  busy?: boolean;
  confirming?: boolean;
  onConfirm: () => void;
  onCancel: () => void;
}

export function ConfirmDialog({
  open = true,
  title,
  description,
  confirmLabel = 'Confirm',
  cancelLabel = 'Cancel',
  tone = 'danger',
  busy = false,
  confirming = false,
  onConfirm,
  onCancel,
}: ConfirmDialogProps) {
  if (!open) {
    return null;
  }

  const isBusy = busy || confirming;
  const confirmButtonClass =
    tone === 'danger'
      ? 'bg-rose-600 text-white hover:bg-rose-500 focus-visible:ring-rose-400'
      : tone === 'accent' || tone === 'primary'
        ? 'bg-[var(--arr-accent-btn-bg)] text-[var(--arr-accent-btn-fg)] hover:bg-[var(--arr-accent-btn-hover)] focus-visible:ring-[var(--arr-accent-ring)]'
        : 'bg-slate-700 text-white hover:bg-slate-600 focus-visible:ring-slate-400';

  return (
    <Modal
      open={open}
      title={title}
      onClose={onCancel}
      dismissible={!isBusy}
      maxWidthClass="max-w-md"
    >
      <div className="space-y-5">
        <div className="text-sm leading-relaxed text-slate-300">{description}</div>
        <div className="flex justify-end gap-2">
          <button
            type="button"
            disabled={isBusy}
            onClick={onCancel}
            className="rounded-lg border border-[#263049] bg-[#141926] px-4 py-2 text-sm font-medium text-slate-200 transition hover:bg-[#1C2336] disabled:opacity-50"
          >
            {cancelLabel}
          </button>
          <button
            type="button"
            disabled={isBusy}
            onClick={onConfirm}
            className={`inline-flex items-center gap-1.5 rounded-lg px-4 py-2 text-sm font-semibold transition focus:outline-none focus-visible:ring-2 disabled:opacity-50 ${confirmButtonClass}`}
          >
            {isBusy ? <Loader2 className="h-4 w-4 animate-spin" aria-hidden="true" /> : null}
            {confirmLabel}
          </button>
        </div>
      </div>
    </Modal>
  );
}
