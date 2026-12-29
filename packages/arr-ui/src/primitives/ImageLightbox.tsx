import { ChevronLeft, ChevronRight, X } from 'lucide-react';
import { useEffect, useRef, useState } from 'react';
import { useDialogFocusTrap } from './Modal';

export interface ImageLightboxItem {
  src: string;
  alt?: string;
  title?: string;
}

interface ImageLightboxBaseProps {
  open?: boolean;
  initialIndex?: number;
  onClose: () => void;
}

export type ImageLightboxProps =
  | (ImageLightboxBaseProps & {
      images: ReadonlyArray<ImageLightboxItem>;
      src?: never;
      alt?: never;
      title?: never;
    })
  | (ImageLightboxBaseProps & {
      images?: never;
      src: string;
      alt?: string;
      title?: string;
    });

function ImageLightboxPanel({
  images,
  initialIndex = 0,
  onClose,
}: {
  images: ReadonlyArray<ImageLightboxItem>;
  initialIndex?: number;
  onClose: () => void;
}) {
  const safeInitial =
    images.length === 0 ? 0 : Math.min(Math.max(0, initialIndex), images.length - 1);
  const [index, setIndex] = useState(safeInitial);
  const backdropMouseDownRef = useRef(false);
  const panelRef = useRef<HTMLDivElement | null>(null);
  const hasMultiple = images.length > 1;
  const activeIndex =
    images.length === 0 ? 0 : Math.min(Math.max(0, index), images.length - 1);
  const activeImage = images[activeIndex];

  useEffect(() => {
    setIndex(safeInitial);
  }, [safeInitial]);

  useEffect(() => {
    if (images.length > 0 && index >= images.length) {
      setIndex(images.length - 1);
    }
  }, [images.length, index]);

  useDialogFocusTrap({
    panelRef,
    onClose,
    dismissible: true,
    extraKeyHandler: (event) => {
      if (!hasMultiple) return;
      if (event.key === 'ArrowLeft') {
        event.preventDefault();
        setIndex((current) => {
          const safeCurrent = Math.min(Math.max(0, current), images.length - 1);
          return (safeCurrent - 1 + images.length) % images.length;
        });
      } else if (event.key === 'ArrowRight') {
        event.preventDefault();
        setIndex((current) => {
          const safeCurrent = Math.min(Math.max(0, current), images.length - 1);
          return (safeCurrent + 1) % images.length;
        });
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
      aria-label={activeImage.alt ?? activeImage.title ?? 'Image preview'}
      onMouseDown={(event) => {
        backdropMouseDownRef.current = event.target === event.currentTarget;
      }}
      onMouseUp={(event) => {
        if (backdropMouseDownRef.current && event.target === event.currentTarget) {
          onClose();
        }
        backdropMouseDownRef.current = false;
      }}
    >
      <div
        ref={panelRef}
        tabIndex={-1}
        className="relative flex max-h-[92vh] max-w-[92vw] flex-col items-center gap-3 focus:outline-none"
        onClick={(event) => event.stopPropagation()}
      >
        <div className="flex w-full items-center justify-between gap-4">
          <div className="flex min-w-0 items-center gap-2">
            {hasMultiple ? (
              <span className="shrink-0 rounded-full bg-black/60 px-3 py-1 text-xs font-medium text-slate-200 tabular-nums">
                {activeIndex + 1} / {images.length}
              </span>
            ) : null}
            {activeImage.title ? (
              <span className="truncate text-sm font-medium text-slate-200">
                {activeImage.title}
              </span>
            ) : null}
          </div>
          <button
            type="button"
            onClick={onClose}
            aria-label="Close image preview"
            className="rounded-lg bg-black/60 p-2 text-slate-200 transition hover:bg-slate-800 hover:text-white focus:outline-none focus-visible:ring-2 focus-visible:ring-[var(--arr-accent-ring)]"
          >
            <X className="h-5 w-5" aria-hidden="true" />
          </button>
        </div>

        <div className="relative flex items-center gap-3">
          {hasMultiple ? (
            <button
              type="button"
              onClick={() =>
                setIndex((current) => {
                  const safeCurrent = Math.min(Math.max(0, current), images.length - 1);
                  return (safeCurrent - 1 + images.length) % images.length;
                })
              }
              aria-label="Previous image"
              className="rounded-full bg-black/60 p-2 text-slate-200 transition hover:bg-slate-800 hover:text-white"
            >
              <ChevronLeft className="h-6 w-6" aria-hidden="true" />
            </button>
          ) : null}

          <img
            src={activeImage.src}
            alt={activeImage.alt ?? activeImage.title ?? 'Preview'}
            className="max-h-[82vh] max-w-[82vw] rounded-lg object-contain shadow-2xl"
          />

          {hasMultiple ? (
            <button
              type="button"
              onClick={() =>
                setIndex((current) => {
                  const safeCurrent = Math.min(Math.max(0, current), images.length - 1);
                  return (safeCurrent + 1) % images.length;
                })
              }
              aria-label="Next image"
              className="rounded-full bg-black/60 p-2 text-slate-200 transition hover:bg-slate-800 hover:text-white"
            >
              <ChevronRight className="h-6 w-6" aria-hidden="true" />
            </button>
          ) : null}
        </div>
      </div>
    </div>
  );
}

export function ImageLightbox(props: ImageLightboxProps) {
  if (props.open === false) {
    return null;
  }

  const images =
    props.images ??
    (props.src ? [{ src: props.src, alt: props.alt, title: props.title }] : []);
  if (images.length === 0) {
    return null;
  }

  return (
    <ImageLightboxPanel
      images={images}
      initialIndex={props.initialIndex}
      onClose={props.onClose}
    />
  );
}
