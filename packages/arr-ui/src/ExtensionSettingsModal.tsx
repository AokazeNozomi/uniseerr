import { useEffect, useRef, useState, type FormEvent } from 'react';
import { Plus, Save } from 'lucide-react';
import { ErrorBanner, Modal } from './ui';

const REDACTED_SENTINEL = '[REDACTED]';

function isSecretLikeSettingKey(key: string): boolean {
  const lower = key.toLowerCase();
  return (
    lower.includes('secret') ||
    lower.includes('password') ||
    lower.includes('apikey') ||
    lower.includes('api_key') ||
    lower.includes('api-key') ||
    lower.includes('x-api-key') ||
    lower.includes('authorization') ||
    lower.includes('token') ||
    lower.includes('cookie') ||
    lower.includes('passphrase') ||
    lower.includes('private_key') ||
    lower.includes('credential')
  );
}

type SettingValueKind = 'string' | 'number' | 'boolean' | 'json';

interface SettingDraftEntry {
  key: string;
  initialValue: unknown;
  valueKind: SettingValueKind;
  value: string;
  dirty: boolean;
  isNew: boolean;
}

function detectValueKind(initialValue: unknown): SettingValueKind {
  if (typeof initialValue === 'number') return 'number';
  if (typeof initialValue === 'boolean') return 'boolean';
  if (initialValue !== null && typeof initialValue === 'object') return 'json';
  return 'string';
}

function formatInitialSettingValue(key: string, initialValue: unknown): string {
  const isRedactedSecret = isSecretLikeSettingKey(key) && initialValue === REDACTED_SENTINEL;
  if (isRedactedSecret || initialValue === null || initialValue === undefined) {
    return '';
  }
  if (typeof initialValue === 'string') {
    return initialValue;
  }
  if (typeof initialValue === 'object') {
    return JSON.stringify(initialValue, null, 2);
  }
  return String(initialValue);
}

function toDraftEntries(settings: Record<string, unknown>): SettingDraftEntry[] {
  return Object.entries(settings).map(([key, initialValue]) => ({
    key,
    initialValue,
    valueKind: detectValueKind(initialValue),
    value: formatInitialSettingValue(key, initialValue),
    dirty: false,
    isNew: false,
  }));
}

function parseEntryValue(entry: SettingDraftEntry): { ok: true; value: unknown } | { ok: false; error: string } {
  switch (entry.valueKind) {
    case 'number': {
      const trimmed = entry.value.trim();
      if (!trimmed) {
        return { ok: false, error: `Setting "${entry.key}" must be a valid number.` };
      }
      const parsed = Number(trimmed);
      if (!Number.isFinite(parsed)) {
        return { ok: false, error: `Setting "${entry.key}" must be a valid number.` };
      }
      return { ok: true, value: parsed };
    }
    case 'boolean': {
      const normalized = entry.value.trim().toLowerCase();
      if (normalized === 'true') return { ok: true, value: true };
      if (normalized === 'false') return { ok: true, value: false };
      return { ok: false, error: `Setting "${entry.key}" must be true or false.` };
    }
    case 'json': {
      try {
        return { ok: true, value: JSON.parse(entry.value) };
      } catch {
        return { ok: false, error: `Setting "${entry.key}" must be valid JSON.` };
      }
    }
    case 'string':
    default:
      return { ok: true, value: entry.value };
  }
}

function serializeSettingsSnapshot(settings: Record<string, unknown>): string | null {
  try {
    return JSON.stringify(settings);
  } catch {
    return null;
  }
}

export function ExtensionSettingsModal({
  extensionName,
  settings,
  saving,
  onSave,
  onClose,
}: {
  extensionName: string;
  settings: Record<string, unknown>;
  saving: boolean;
  onSave: (updates: Record<string, unknown>) => Promise<void>;
  onClose: () => void;
}) {
  const [entries, setEntries] = useState<SettingDraftEntry[]>(() => toDraftEntries(settings));
  const [newKey, setNewKey] = useState('');
  const [newValue, setNewValue] = useState('');
  const [error, setError] = useState<string | null>(null);
  const previousPropsRef = useRef<{
    extensionName: string;
    settings: Record<string, unknown>;
    settingsSnapshot: string | null;
  }>({
    extensionName,
    settings,
    settingsSnapshot: serializeSettingsSnapshot(settings),
  });

  useEffect(() => {
    const previous = previousPropsRef.current;
    const nextSnapshot = serializeSettingsSnapshot(settings);
    const settingsChanged =
      previous.settingsSnapshot !== null && nextSnapshot !== null
        ? previous.settingsSnapshot !== nextSnapshot
        : !Object.is(previous.settings, settings);
    if (previous.extensionName !== extensionName || settingsChanged) {
      previousPropsRef.current = {
        extensionName,
        settings,
        settingsSnapshot: nextSnapshot,
      };
      setEntries(toDraftEntries(settings));
      setNewKey('');
      setNewValue('');
      setError(null);
    }
  }, [extensionName, settings]);

  function handleEntryChange(targetKey: string, nextValue: string) {
    setError(null);
    setEntries((current) =>
      current.map((entry) =>
        entry.key === targetKey ? { ...entry, value: nextValue, dirty: true } : entry,
      ),
    );
  }

  function handleAddSetting() {
    const trimmedKey = newKey.trim();
    if (!trimmedKey) {
      setError('Enter a setting key before adding.');
      return;
    }
    if (entries.some((entry) => entry.key === trimmedKey)) {
      setError(`Setting "${trimmedKey}" already exists.`);
      return;
    }
    setError(null);
    setEntries((current) => [
      ...current,
      {
        key: trimmedKey,
        initialValue: undefined,
        valueKind: 'string',
        value: newValue,
        dirty: true,
        isNew: true,
      },
    ]);
    setNewKey('');
    setNewValue('');
  }

  async function handleSubmit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (saving) return;
    setError(null);
    const updates: Record<string, unknown> = {};
    for (const entry of entries) {
      const secret = isSecretLikeSettingKey(entry.key);
      if (secret && entry.value === '') {
        continue;
      }
      if (entry.dirty || entry.isNew) {
        const parsed = parseEntryValue(entry);
        if (!parsed.ok) {
          setError(parsed.error);
          return;
        }
        updates[entry.key] = parsed.value;
      }
    }

    const trimmedNewKey = newKey.trim();
    if (trimmedNewKey) {
      if (entries.some((entry) => entry.key === trimmedNewKey)) {
        setError(`Setting "${trimmedNewKey}" already exists.`);
        return;
      }
      const newIsSecret = isSecretLikeSettingKey(trimmedNewKey);
      if (!(newIsSecret && newValue === '')) {
        updates[trimmedNewKey] = newValue;
      }
    }

    if (Object.keys(updates).length === 0) {
      onClose();
      return;
    }

    try {
      await onSave(updates);
    } catch (caught) {
      setError(caught instanceof Error ? caught.message : 'Failed to save extension settings.');
    }
  }

  const newKeyIsSecret = isSecretLikeSettingKey(newKey.trim());

  return (
    <Modal
      title={`Settings — ${extensionName}`}
      subtitle="Leave stored secret fields blank to keep their current value."
      onClose={onClose}
      dismissible={!saving}
      maxWidthClass="max-w-lg"
    >
      <form onSubmit={handleSubmit} className="space-y-4">
        {error ? <ErrorBanner message={error} /> : null}

        {entries.length === 0 ? (
          <p className="rounded-lg border border-[#1F2638] bg-[#0B0D14] p-4 text-center text-xs text-slate-400">
            No settings configured yet. Add a setting below.
          </p>
        ) : (
          <div className="space-y-3">
            {entries.map((entry) => {
              const secret = isSecretLikeSettingKey(entry.key);
              const isStoredSecret = secret && entry.initialValue === REDACTED_SENTINEL;
              const inputId = `ext-setting-${entry.key}`;
              return (
                <div key={entry.key}>
                  <label
                    htmlFor={inputId}
                    className="mb-1 flex items-center justify-between text-xs font-medium text-slate-300"
                  >
                    <span className="font-mono">{entry.key}</span>
                    {isStoredSecret ? (
                      <span className="text-[11px] font-normal text-emerald-300">Stored</span>
                    ) : null}
                  </label>
                  {entry.valueKind === 'json' ? (
                    <textarea
                      id={inputId}
                      rows={3}
                      autoComplete="off"
                      spellCheck={false}
                      value={entry.value}
                      onChange={(event) => handleEntryChange(entry.key, event.target.value)}
                      placeholder={
                        isStoredSecret ? 'Stored (leave blank to keep)' : 'Enter JSON value'
                      }
                      className="w-full rounded-lg border border-[#263049] bg-[#0B0D14] px-3 py-2 font-mono text-sm text-white placeholder-slate-500 focus:border-[var(--arr-accent-border)] focus:outline-none"
                    />
                  ) : !secret && entry.valueKind === 'boolean' ? (
                    <select
                      id={inputId}
                      value={entry.value}
                      onChange={(event) => handleEntryChange(entry.key, event.target.value)}
                      className="w-full rounded-lg border border-[#263049] bg-[#0B0D14] px-3 py-2 text-sm text-white focus:border-[var(--arr-accent-border)] focus:outline-none"
                    >
                      <option value="true">true</option>
                      <option value="false">false</option>
                    </select>
                  ) : (
                    <input
                      id={inputId}
                      type={secret ? 'password' : 'text'}
                      inputMode={!secret && entry.valueKind === 'number' ? 'decimal' : undefined}
                      autoComplete="off"
                      value={entry.value}
                      onChange={(event) => handleEntryChange(entry.key, event.target.value)}
                      placeholder={
                        isStoredSecret ? 'Stored (leave blank to keep)' : 'Enter value'
                      }
                      className="w-full rounded-lg border border-[#263049] bg-[#0B0D14] px-3 py-2 text-sm text-white placeholder-slate-500 focus:border-[var(--arr-accent-border)] focus:outline-none"
                    />
                  )}
                </div>
              );
            })}
          </div>
        )}

        <div className="space-y-2 border-t border-[#1F2638] pt-4">
          <div className="text-xs font-semibold uppercase tracking-wide text-slate-400">
            Add setting
          </div>
          <div className="grid grid-cols-1 gap-2 sm:grid-cols-[1fr_1fr_auto]">
            <input
              type="text"
              aria-label="New setting key"
              value={newKey}
              onChange={(event) => {
                setError(null);
                setNewKey(event.target.value);
              }}
              placeholder="Key"
              className="rounded-lg border border-[#263049] bg-[#0B0D14] px-3 py-2 font-mono text-sm text-white placeholder-slate-500 focus:border-[var(--arr-accent-border)] focus:outline-none"
            />
            <input
              type={newKeyIsSecret ? 'password' : 'text'}
              aria-label="New setting value"
              autoComplete="off"
              value={newValue}
              onChange={(event) => {
                setError(null);
                setNewValue(event.target.value);
              }}
              placeholder="Value"
              className="rounded-lg border border-[#263049] bg-[#0B0D14] px-3 py-2 text-sm text-white placeholder-slate-500 focus:border-[var(--arr-accent-border)] focus:outline-none"
            />
            <button
              type="button"
              onClick={handleAddSetting}
              className="inline-flex items-center justify-center gap-1 rounded-lg border border-[#263049] bg-[#141926] px-3 py-2 text-xs font-medium text-slate-200 transition hover:bg-[#1C2336]"
            >
              <Plus className="h-3.5 w-3.5" />
              Add
            </button>
          </div>
        </div>

        <div className="flex justify-end gap-2 border-t border-[#1F2638] pt-4">
          <button
            type="button"
            disabled={saving}
            onClick={onClose}
            className="rounded-lg border border-[#263049] bg-[#141926] px-4 py-2 text-sm font-medium text-slate-200 transition hover:bg-[#1C2336] disabled:opacity-50"
          >
            Cancel
          </button>
          <button
            type="submit"
            disabled={saving}
            className="inline-flex items-center gap-1.5 rounded-lg bg-[var(--arr-accent-btn-bg)] px-4 py-2 text-sm font-semibold text-[var(--arr-accent-btn-fg)] transition hover:bg-[var(--arr-accent-btn-hover)] disabled:opacity-50"
          >
            <Save className="h-4 w-4" />
            {saving ? 'Saving…' : 'Save Settings'}
          </button>
        </div>
      </form>
    </Modal>
  );
}
