import { Loader2 } from 'lucide-react';

export function LoadingState({
  label = 'Loading…',
  className = 'py-12',
}: {
  label?: string;
  className?: string;
}) {
  return (
    <div className={`flex items-center justify-center text-slate-400 ${className}`}>
      <Loader2 className="mr-2 h-5 w-5 animate-spin text-indigo-400" aria-hidden="true" />
      {label}
    </div>
  );
}
