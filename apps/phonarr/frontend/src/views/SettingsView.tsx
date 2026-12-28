import { useCallback, useEffect, useState, type FormEvent } from 'react';
import { api, ApiError } from '../api/client';
import type { PhonarrSettings } from '../api/types';
import {
  ArrSettingsShell,
  isAbortError,
  useLatestRequest,
} from '@uniseerr/arr-ui';

const DOCS_URL = 'https://aokazenozomi.github.io/uniseerr/phonarr/';

export function SettingsView() {
  const [settings, setSettings] = useState<PhonarrSettings | null>(null);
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
        preferLossless: settings.preferLossless,
        transcodeWavToFlac: settings.transcodeWavToFlac,
        defaultLrcMode: settings.defaultLrcMode,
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
      description="Audio pipeline defaults and read-only integration status. Endpoints, paths, and secrets are managed via environment variables."
      docsUrl={DOCS_URL}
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
      error={error}
      notice={notice}
      onRefresh={() => void loadSettings()}
      onSubmit={handleSave}
      preferencesTitle="Audio Pipeline Preferences"
      preferencesDescription="Runtime defaults persisted in Phonarr's settings database."
    >
      {settings ? (
        <>
          <div className="grid grid-cols-1 gap-4 sm:grid-cols-2">
            <label className="flex items-center justify-between rounded-lg border border-[#1F2638] bg-[#0B0D14] p-3 text-sm">
              <span className="text-slate-200">Prefer lossless releases</span>
              <input
                type="checkbox"
                disabled={saving}
                checked={settings.preferLossless}
                onChange={(event) =>
                  setSettings((current) =>
                    current ? { ...current, preferLossless: event.target.checked } : current,
                  )
                }
                className="h-4 w-4 accent-indigo-500 disabled:opacity-50"
              />
            </label>

            <label className="flex items-center justify-between rounded-lg border border-[#1F2638] bg-[#0B0D14] p-3 text-sm">
              <span className="text-slate-200">Transcode WAV to FLAC</span>
              <input
                type="checkbox"
                disabled={saving}
                checked={settings.transcodeWavToFlac}
                onChange={(event) =>
                  setSettings((current) =>
                    current ? { ...current, transcodeWavToFlac: event.target.checked } : current,
                  )
                }
                className="h-4 w-4 accent-indigo-500 disabled:opacity-50"
              />
            </label>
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
              className="w-full rounded-lg border border-[#263049] bg-[#0B0D14] px-3 py-2 text-sm text-white focus:border-indigo-500 focus:outline-none disabled:opacity-50"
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
