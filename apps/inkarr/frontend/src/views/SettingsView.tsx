import { useCallback, useEffect, useState, type FormEvent } from 'react';
import {
  ArrSettingsShell,
  isAbortError,
  ToggleSwitch,
  useLatestRequest,
} from '@uniseerr/arr-ui';
import { api, ApiError } from '../api/client';
import type { InkarrSettings, UpdateSettingsInput } from '../api/types';

const MONITOR_CADENCE_OPTIONS: ReadonlyArray<{ value: number; label: string }> = [
  { value: 0, label: 'Disabled (0)' },
  { value: 3, label: 'Every 3 days' },
  { value: 7, label: 'Weekly (7 days)' },
  { value: 14, label: 'Biweekly (14 days)' },
  { value: 30, label: 'Monthly (30 days)' },
];

export function SettingsView() {
  const [settings, setSettings] = useState<InkarrSettings | null>(null);
  const [savedSettings, setSavedSettings] = useState<InkarrSettings | null>(null);
  const [loading, setLoading] = useState(true);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(null);
  const loadRequest = useLatestRequest();

  const loadSettings = useCallback(async () => {
    const handle = loadRequest.begin();
    setLoading(true);
    setError(null);
    try {
      const data = await api.getSettings();
      if (!handle.isCurrent()) return;
      setSettings(data);
      setSavedSettings(data);
    } catch (caught) {
      if (!handle.isCurrent() || isAbortError(caught)) return;
      setError(caught instanceof ApiError ? caught.message : 'Failed to load settings.');
    } finally {
      if (handle.isCurrent()) {
        setLoading(false);
      }
    }
  }, [loadRequest]);

  useEffect(() => {
    void loadSettings();
  }, [loadSettings]);

  const isDirty = Boolean(
    settings &&
      savedSettings &&
      (settings.autoHydrateAniList !== savedSettings.autoHydrateAniList ||
        settings.chapterMonitorIntervalDays !== savedSettings.chapterMonitorIntervalDays ||
        settings.autoMonitorManga !== savedSettings.autoMonitorManga),
  );

  async function handleSave(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (!settings) return;
    loadRequest.cancel();
    setLoading(false);
    setSaving(true);
    setError(null);
    setNotice(null);
    try {
      const updates: UpdateSettingsInput = {};
      if (!savedSettings || settings.autoHydrateAniList !== savedSettings.autoHydrateAniList) {
        updates.autoHydrateAniList = settings.autoHydrateAniList;
      }
      if (
        !savedSettings ||
        settings.chapterMonitorIntervalDays !== savedSettings.chapterMonitorIntervalDays
      ) {
        updates.chapterMonitorIntervalDays = settings.chapterMonitorIntervalDays;
      }
      if (!savedSettings || settings.autoMonitorManga !== savedSettings.autoMonitorManga) {
        updates.autoMonitorManga = settings.autoMonitorManga;
      }
      const updated = await api.updateSettings(updates);
      setSettings(updated);
      setSavedSettings(updated);
      setNotice('Settings saved.');
    } catch (caught) {
      setError(caught instanceof ApiError ? caught.message : 'Failed to save settings.');
    } finally {
      setSaving(false);
    }
  }

  return (
    <ArrSettingsShell
      integrations={settings?.integrations ?? []}
      paths={
        settings
          ? [
              {
                id: 'manga-dir',
                label: 'Manga Library Directory',
                envVar: 'MANGA_DIR',
                path: settings.mangaPath,
              },
              {
                id: 'doujinshi-dir',
                label: 'Doujinshi Library Directory',
                envVar: 'DOUJINSHI_DIR',
                path: settings.doujinshiPath,
              },
            ]
          : []
      }
      loading={loading}
      saving={saving}
      hasData={settings !== null}
      isDirty={isDirty}
      error={error}
      notice={notice}
      onRefresh={() => void loadSettings()}
      onSubmit={handleSave}
      preferencesTitle="Library Pipeline Preferences"
    >
      <div className="grid grid-cols-1 gap-4">
        <ToggleSwitch
          label="Automatically fetch AniList metadata"
          checked={settings?.autoHydrateAniList ?? true}
          disabled={saving}
          onChange={(checked) =>
            setSettings((current) =>
              current ? { ...current, autoHydrateAniList: checked } : current,
            )
          }
        />

        <div className="flex flex-col gap-1.5 sm:max-w-xs">
          <label
            htmlFor="chapter-monitor-cadence"
            className="text-sm font-medium text-slate-200"
          >
            Chapter Monitor Cadence
          </label>
          <select
            id="chapter-monitor-cadence"
            value={String(settings?.chapterMonitorIntervalDays ?? 7)}
            disabled={saving}
            onChange={(event) => {
              const parsed = Number.parseInt(event.target.value, 10);
              setSettings((current) =>
                current ? { ...current, chapterMonitorIntervalDays: parsed } : current,
              );
            }}
            className="rounded-lg border border-[#232B40] bg-[#0B0D14] px-3 py-2 text-sm text-white focus:border-[var(--arr-accent-border)] focus:outline-none disabled:opacity-50"
          >
            {MONITOR_CADENCE_OPTIONS.map((option) => (
              <option key={option.value} value={String(option.value)}>
                {option.label}
              </option>
            ))}
          </select>
        </div>

        <ToggleSwitch
          label="Auto-monitor new multi-chapter manga"
          checked={settings?.autoMonitorManga ?? false}
          disabled={saving}
          onChange={(checked) =>
            setSettings((current) =>
              current ? { ...current, autoMonitorManga: checked } : current,
            )
          }
        />
      </div>
    </ArrSettingsShell>
  );
}
