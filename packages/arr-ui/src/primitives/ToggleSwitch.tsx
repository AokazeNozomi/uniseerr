import { useId } from 'react';

export interface ToggleSwitchProps {
  id?: string;
  label?: string;
  ariaLabelledBy?: string;
  checked: boolean;
  disabled?: boolean;
  size?: 'sm' | 'md';
  onChange: (checked: boolean) => void;
  className?: string;
}

export function ToggleSwitch({
  id,
  label,
  ariaLabelledBy,
  checked,
  disabled = false,
  size = 'md',
  onChange,
  className = '',
}: ToggleSwitchProps) {
  const trackSize = size === 'sm' ? 'h-5 w-9' : 'h-6 w-11';
  const thumbSize = size === 'sm' ? 'h-3.5 w-3.5' : 'h-4 w-4';
  const thumbShift = size === 'sm' ? 'translate-x-[18px]' : 'translate-x-[22px]';

  return (
    <button
      id={id}
      type="button"
      role="switch"
      aria-checked={checked}
      aria-label={ariaLabelledBy ? undefined : label}
      aria-labelledby={ariaLabelledBy}
      disabled={disabled}
      onClick={() => {
        if (!disabled) {
          onChange(!checked);
        }
      }}
      className={`relative inline-flex shrink-0 items-center rounded-full border transition-colors focus:outline-none focus-visible:ring-2 focus-visible:ring-[var(--arr-accent-ring)] focus-visible:ring-offset-2 focus-visible:ring-offset-[#0b0f19] disabled:cursor-not-allowed disabled:opacity-50 ${trackSize} ${
        checked
          ? 'border-[var(--arr-accent-border)] bg-[var(--arr-accent-500)]'
          : 'border-[#2D3854] bg-[#1A2133] hover:bg-[#232B40]'
      } ${className}`}
    >
      <span
        aria-hidden="true"
        className={`pointer-events-none inline-block transform rounded-full bg-white shadow transition-transform ${thumbSize} ${
          checked ? thumbShift : 'translate-x-[3px]'
        }`}
      />
    </button>
  );
}

export interface ToggleSwitchCardProps {
  id?: string;
  label: string;
  description?: string;
  checked: boolean;
  disabled?: boolean;
  size?: 'sm' | 'md';
  onChange: (checked: boolean) => void;
  className?: string;
}

export function ToggleSwitchCard({
  id,
  label,
  description,
  checked,
  disabled = false,
  size = 'md',
  onChange,
  className = '',
}: ToggleSwitchCardProps) {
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
      <ToggleSwitch
        id={switchId}
        ariaLabelledBy={labelId}
        checked={checked}
        disabled={disabled}
        size={size}
        onChange={onChange}
      />
    </div>
  );
}
