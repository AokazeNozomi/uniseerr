import { ToggleSwitch } from '@uniseerr/arr-ui/primitives';
import { Eye, EyeOff, RotateCcw, Trash2 } from 'lucide-react';
import type { RedactedSettingField } from '../../core/api/types';
import { Badge } from '../../core/ui/Badge';

export function initialFieldValue(field: RedactedSettingField): string | boolean {
  if (field.secret) {
    return '';
  }
  if (field.type === 'boolean') {
    return typeof field.value === 'boolean'
      ? field.value
      : typeof field.defaultValue === 'boolean'
        ? field.defaultValue
        : false;
  }
  if (field.value !== undefined && field.value !== null) {
    return String(field.value);
  }
  if (field.defaultValue !== undefined && field.defaultValue !== null) {
    return String(field.defaultValue);
  }
  return '';
}

export function ExtensionSchemaFieldList({
  extensionId,
  fields,
  draftOverrides,
  clearedSecrets,
  revealedSecrets,
  onFieldChange,
  onToggleReveal,
  onToggleClearSecret,
}: {
  extensionId: string;
  fields: RedactedSettingField[];
  draftOverrides: Record<string, string | boolean>;
  clearedSecrets: ReadonlySet<string>;
  revealedSecrets: ReadonlySet<string>;
  onFieldChange: (key: string, value: string | boolean) => void;
  onToggleReveal: (key: string) => void;
  onToggleClearSecret: (key: string) => void;
}) {
  if (fields.length === 0) {
    return (
      <p className="rounded-xl border border-slate-800 bg-[#0b0f19] p-4 text-center text-sm text-slate-400">
        This extension has no configurable settings.
      </p>
    );
  }

  return (
    <div className="space-y-4">
      {fields.map((field) => {
        const inputId = `ext-setting-${extensionId}-${field.key}`;
        const isClearing = clearedSecrets.has(field.key);
        const isRevealed = revealedSecrets.has(field.key);
        const currentValue =
          field.key in draftOverrides ? draftOverrides[field.key] : initialFieldValue(field);
        const canClearStoredSecret = field.secret && field.hasValue && !field.usesEnvFallback;

        if (field.type === 'boolean' && !field.secret) {
          return (
            <div
              key={field.key}
              className="flex items-center justify-between gap-4 rounded-xl border border-slate-800 bg-[#0b0f19]/70 px-4 py-3"
            >
              <div className="min-w-0">
                <label htmlFor={inputId} className="block text-sm font-medium text-slate-100">
                  {field.label}
                </label>
                {field.description ? (
                  <p className="mt-0.5 text-xs text-slate-400">{field.description}</p>
                ) : null}
              </div>
              <ToggleSwitch
                id={inputId}
                checked={Boolean(currentValue)}
                onChange={(next) => onFieldChange(field.key, next)}
                label={field.label}
              />
            </div>
          );
        }

        return (
          <div key={field.key} className="space-y-1.5">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <label htmlFor={inputId} className="text-xs font-medium text-slate-200">
                {field.label}
                {field.required ? <span className="ml-1 text-amber-300">*</span> : null}
              </label>
              <div className="flex items-center gap-1.5">
                {field.secret && field.usesEnvFallback ? (
                  <Badge tone="sky">Using server env key</Badge>
                ) : field.secret && field.hasValue && !isClearing ? (
                  <Badge tone="emerald">Configured</Badge>
                ) : isClearing ? (
                  <Badge tone="rose">Will clear</Badge>
                ) : null}
              </div>
            </div>

            {field.type === 'select' && !field.secret ? (
              <select
                id={inputId}
                value={typeof currentValue === 'string' ? currentValue : ''}
                onChange={(event) => onFieldChange(field.key, event.target.value)}
                className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2 text-sm text-white focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
              >
                {!field.required ? <option value="">Default</option> : null}
                {(field.options ?? []).map((option) => (
                  <option key={option} value={option}>
                    {option}
                  </option>
                ))}
              </select>
            ) : field.secret ? (
              <div className="flex items-center gap-2">
                <div className="relative flex-1">
                  <input
                    id={inputId}
                    type={isRevealed ? 'text' : 'password'}
                    disabled={isClearing}
                    autoComplete="off"
                    value={typeof currentValue === 'string' ? currentValue : ''}
                    onChange={(event) => onFieldChange(field.key, event.target.value)}
                    placeholder={
                      isClearing
                        ? 'Will be cleared on save'
                        : field.usesEnvFallback
                          ? 'Using server env key (enter to override)'
                          : field.hasValue
                            ? 'Configured (leave blank to keep)'
                            : `Enter ${field.label}`
                    }
                    className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] py-2 pr-10 pl-3.5 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30 disabled:opacity-50"
                  />
                  <button
                    type="button"
                    onClick={() => onToggleReveal(field.key)}
                    aria-label={isRevealed ? `Hide ${field.label}` : `Show ${field.label}`}
                    className="absolute top-1/2 right-2.5 -translate-y-1/2 rounded p-1 text-slate-400 hover:text-white"
                  >
                    {isRevealed ? (
                      <EyeOff className="h-4 w-4" aria-hidden="true" />
                    ) : (
                      <Eye className="h-4 w-4" aria-hidden="true" />
                    )}
                  </button>
                </div>
                {canClearStoredSecret ? (
                  <button
                    type="button"
                    onClick={() => onToggleClearSecret(field.key)}
                    aria-label={
                      isClearing ? `Undo clearing ${field.label}` : `Clear ${field.label}`
                    }
                    className="inline-flex h-[38px] shrink-0 items-center gap-1 rounded-xl border border-slate-700 bg-slate-900/70 px-3 text-xs font-medium text-slate-300 transition hover:border-slate-600 hover:text-white"
                  >
                    {isClearing ? (
                      <>
                        <RotateCcw className="h-3.5 w-3.5" aria-hidden="true" />
                        Undo
                      </>
                    ) : (
                      <>
                        <Trash2 className="h-3.5 w-3.5" aria-hidden="true" />
                        Clear
                      </>
                    )}
                  </button>
                ) : null}
              </div>
            ) : (
              <input
                id={inputId}
                type={field.type === 'number' ? 'number' : 'text'}
                value={typeof currentValue === 'string' ? currentValue : ''}
                onChange={(event) => onFieldChange(field.key, event.target.value)}
                placeholder={
                  field.defaultValue !== undefined && field.defaultValue !== null
                    ? String(field.defaultValue)
                    : `Enter ${field.label}`
                }
                className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
              />
            )}

            {field.description ? (
              <p className="text-xs text-slate-400">{field.description}</p>
            ) : null}
          </div>
        );
      })}
    </div>
  );
}
