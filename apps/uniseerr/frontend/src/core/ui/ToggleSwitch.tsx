export function ToggleSwitch({
  checked,
  onChange,
  label,
  disabled = false,
  size = 'md',
  id,
}: {
  checked: boolean;
  onChange: (nextChecked: boolean) => void;
  label: string;
  disabled?: boolean;
  size?: 'sm' | 'md';
  id?: string;
}) {
  const trackSize = size === 'sm' ? 'h-5 w-9' : 'h-6 w-11';
  const thumbSize = size === 'sm' ? 'h-3.5 w-3.5' : 'h-4 w-4';
  const thumbShift = size === 'sm' ? 'translate-x-[18px]' : 'translate-x-[22px]';

  return (
    <button
      id={id}
      type="button"
      role="switch"
      aria-checked={checked}
      aria-label={label}
      disabled={disabled}
      onClick={() => {
        if (!disabled) {
          onChange(!checked);
        }
      }}
      className={`relative inline-flex shrink-0 cursor-pointer items-center rounded-full border transition-colors focus:outline-none focus-visible:ring-2 focus-visible:ring-sky-400 focus-visible:ring-offset-2 focus-visible:ring-offset-[#0b0f19] disabled:cursor-not-allowed disabled:opacity-50 ${trackSize} ${
        checked
          ? 'border-sky-400/50 bg-sky-500'
          : 'border-slate-600/80 bg-slate-800 hover:bg-slate-700'
      }`}
    >
      <span
        aria-hidden="true"
        className={`pointer-events-none inline-block rounded-full bg-white shadow transition-transform ${thumbSize} ${
          checked ? thumbShift : 'translate-x-[3px]'
        }`}
      />
    </button>
  );
}
