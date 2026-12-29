import type { ReactNode } from 'react';

export type BadgeTone = 'neutral' | 'sky' | 'emerald' | 'amber' | 'rose';
export type BadgeSize = 'sm' | 'md';

const BADGE_STYLES: Record<BadgeTone, string> = {
  neutral: 'border-slate-700/80 bg-slate-800/70 text-slate-300',
  sky: 'border-sky-500/40 bg-sky-500/15 text-sky-300',
  emerald: 'border-emerald-500/40 bg-emerald-500/15 text-emerald-300',
  amber: 'border-amber-500/40 bg-amber-500/15 text-amber-300',
  rose: 'border-rose-500/40 bg-rose-500/15 text-rose-300',
};

const BADGE_SIZES: Record<BadgeSize, string> = {
  sm: 'text-[11px] font-semibold tracking-wide',
  md: 'text-xs font-medium',
};

export interface BadgeProps {
  children: ReactNode;
  tone?: BadgeTone;
  size?: BadgeSize;
  className?: string;
  title?: string;
}

export function Badge({
  children,
  tone = 'neutral',
  size = 'md',
  className = '',
  title,
}: BadgeProps) {
  return (
    <span
      title={title}
      className={`inline-flex items-center gap-1 rounded-full border px-2 py-0.5 ${BADGE_SIZES[size]} ${BADGE_STYLES[tone]} ${className}`}
    >
      {children}
    </span>
  );
}
