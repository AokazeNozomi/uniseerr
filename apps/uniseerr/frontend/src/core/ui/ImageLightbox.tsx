import { X } from 'lucide-react';
import { useEffect } from 'react';
import { isTopOverlayDialog, popOverlayDialog, pushOverlayDialog } from './ModalDialog';

export function ImageLightbox({
  open,
  src,
  alt,
  onClose,
}: {
  open: boolean;
  src: string;
  alt: string;
  onClose: () => void;
}) {
  useEffect(() => {
    if (!open) {
      return;
    }
    const token = pushOverlayDialog();
    function handleKeyDown(event: KeyboardEvent) {
      if (event.key === 'Escape' && isTopOverlayDialog(token)) {
        onClose();
      }
    }
    window.addEventListener('keydown', handleKeyDown);
    return () => {
      window.removeEventListener('keydown', handleKeyDown);
      popOverlayDialog(token);
    };
  }, [open, onClose]);

  if (!open) {
    return null;
  }

  return (
    <div
      role="dialog"
      aria-modal="true"
      aria-label={alt}
      onClick={(event) => {
        if (event.target === event.currentTarget) {
          onClose();
        }
      }}
      className="fixed inset-0 z-[70] flex items-center justify-center bg-slate-950/92 p-4 backdrop-blur-md"
    >
      <button
        type="button"
        onClick={onClose}
        aria-label="Close image preview"
        className="absolute top-4 right-4 rounded-full border border-slate-700/80 bg-slate-900/80 p-2 text-slate-200 transition hover:bg-slate-800 hover:text-white focus:outline-none focus-visible:ring-2 focus-visible:ring-sky-400"
      >
        <X className="h-5 w-5" aria-hidden="true" />
      </button>
      <img
        src={src}
        alt={alt}
        className="max-h-[90vh] max-w-[92vw] rounded-2xl object-contain shadow-2xl"
      />
    </div>
  );
}
