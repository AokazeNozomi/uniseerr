import { useCallback, useEffect, useState, type FormEvent } from 'react';
import {
  ArrSettingsShell,
  isAbortError,
  ToggleSwitch,
  useLatestRequest,
} from '@uniseerr/arr-ui';
import { api, ApiError } from '../api/client';
import type { InkarrSettings } from '../api/types';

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
      settings.autoHydrateAniList !== savedSettings.autoHydrateAniList,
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
        autoHydrateAniList: settings.autoHydrateAniList,
      });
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
      </div>
    </ArrSettingsShell>
  );
}
