import { useCallback, useEffect, useState, type FormEvent } from 'react';
import { api, ApiError } from '../api/client';
import type { PhonarrSettings } from '../api/types';
import {
  ArrSettingsShell,
  isAbortError,
  ToggleSwitch,
  useLatestRequest,
  useToast,
} from '@uniseerr/arr-ui';

export function SettingsView() {
  const toast = useToast();
  const [settings, setSettings] = useState<PhonarrSettings | null>(null);
  const [savedSettings, setSavedSettings] = useState<PhonarrSettings | null>(null);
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
      (settings.preferLossless !== savedSettings.preferLossless ||
        settings.transcodeWavToFlac !== savedSettings.transcodeWavToFlac ||
        settings.defaultLrcMode !== savedSettings.defaultLrcMode),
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
      const updated = await api.updateSettings({
        preferLossless: settings.preferLossless,
        transcodeWavToFlac: settings.transcodeWavToFlac,
        defaultLrcMode: settings.defaultLrcMode,
      });
      setSettings(updated);
      setSavedSettings(updated);
      setNotice('Settings saved.');
      toast.success('Settings saved.');
    } catch (caught) {
      const message = caught instanceof ApiError ? caught.message : 'Failed to save settings.';
      setError(message);
      toast.error(message);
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
                id: 'asmr-dir',
                label: 'ASMR Library Directory',
                envVar: 'ASMR_DIR',
                path: settings.libraryPath,
              },
              {
                id: 'doujinshi-dir',
                label: 'Doujinshi Export Directory',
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
      preferencesTitle="Audio Pipeline Preferences"
    >
      {settings ? (
        <>
          <div className="grid grid-cols-1 gap-4 sm:grid-cols-2">
            <ToggleSwitch
              id="prefer-lossless"
              label="Prefer lossless releases"
              checked={settings.preferLossless}
              disabled={saving}
              onChange={(checked) =>
                setSettings((current) =>
                  current ? { ...current, preferLossless: checked } : current,
                )
              }
            />

            <ToggleSwitch
              id="transcode-wav-to-flac"
              label="Transcode WAV to FLAC"
              checked={settings.transcodeWavToFlac}
              disabled={saving}
              onChange={(checked) =>
                setSettings((current) =>
                  current ? { ...current, transcodeWavToFlac: checked } : current,
                )
              }
            />
          </div>

          <div className="max-w-sm">
            <label htmlFor="default-lrc-mode" className="mb-1 block text-xs font-medium text-slate-400">
              Default LRC Mode
            </label>
            <select
              id="default-lrc-mode"
              disabled={saving}
              value={settings.defaultLrcMode}
              onChange={(event) =>
                setSettings((current) =>
                  current
                    ? {
                        ...current,
                        defaultLrcMode: event.target.value as 'en-only' | 'bilingual',
                      }
                    : current,
                )
              }
              className="w-full rounded-lg border border-[#263049] bg-[#0B0D14] px-3 py-2 text-sm text-white focus:border-[var(--arr-accent-border)] focus:outline-none disabled:opacity-50"
            >
              <option value="bilingual">Bilingual (JP + EN)</option>
              <option value="en-only">English Only</option>
            </select>
          </div>
        </>
      ) : null}
    </ArrSettingsShell>
  );
}
