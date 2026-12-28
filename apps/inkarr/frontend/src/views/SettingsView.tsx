import { useCallback, useEffect, useState, type FormEvent } from 'react';
import {
  ArrSettingsShell,
  isAbortError,
  useLatestRequest,
} from '@uniseerr/arr-ui';
import { api, ApiError } from '../api/client';
import type { InkarrSettings } from '../api/types';

const DOCS_URL = 'https://aokazenozomi.github.io/uniseerr/inkarr/';

export function SettingsView() {
  const [settings, setSettings] = useState<InkarrSettings | null>(null);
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
      setNotice('Settings saved.');
    } catch (caught) {
      setError(caught instanceof ApiError ? caught.message : 'Failed to save settings.');
    } finally {
      setSaving(false);
    }
  }

  return (
    <ArrSettingsShell
      description="Packaging and hydration defaults plus read-only integration status. Endpoints, paths, and secrets are managed via environment variables."
      docsUrl={DOCS_URL}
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
      error={error}
      notice={notice}
      onRefresh={() => void loadSettings()}
      onSubmit={handleSave}
      preferencesTitle="Library Pipeline Preferences"
      preferencesDescription="Runtime defaults persisted in Inkarr's settings database."
    >
      <div className="grid grid-cols-1 gap-4">
        <label className="flex items-center justify-between rounded-lg border border-[#1F2638] bg-[#0B0D14] p-3 text-sm">
          <span className="text-slate-200">Auto-hydrate AniList metadata</span>
          <input
            type="checkbox"
            checked={settings?.autoHydrateAniList ?? true}
            disabled={saving}
            onChange={(event) =>
              setSettings((current) =>
                current
                  ? { ...current, autoHydrateAniList: event.target.checked }
                  : current,
              )
            }
            className="h-4 w-4 accent-indigo-500 disabled:opacity-50"
          />
        </label>
      </div>
    </ArrSettingsShell>
  );
}
