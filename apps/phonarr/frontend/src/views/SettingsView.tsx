import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { useState, type FormEvent } from 'react';
import {
  arrQueryKeys,
  ArrSettingsShell,
  formatActionError,
  ToggleSwitch,
  useToast,
} from '@uniseerr/arr-ui';
import { api } from '../api/client';
import type { PhonarrSettings, UpdateSettingsInput } from '../api/types';

export function SettingsView() {
  const queryClient = useQueryClient();
  const toast = useToast();
  const [draft, setDraft] = useState<UpdateSettingsInput>({});

  const settingsQuery = useQuery({
    queryKey: arrQueryKeys.settings,
    queryFn: ({ signal }) => api.getSettings(signal),
  });

  const saved = settingsQuery.data ?? null;
  const effective: PhonarrSettings | null = saved ? { ...saved, ...draft } : null;

  const isDirty = Boolean(
    saved &&
      effective &&
      (effective.preferLossless !== saved.preferLossless ||
        effective.transcodeWavToFlac !== saved.transcodeWavToFlac ||
        effective.defaultLrcMode !== saved.defaultLrcMode),
  );

  const saveMutation = useMutation({
    mutationFn: (updates: UpdateSettingsInput) => api.updateSettings(updates),
    onMutate: async () => {
      await queryClient.cancelQueries({ queryKey: arrQueryKeys.settings });
    },
    onSuccess: (updated) => {
      queryClient.setQueryData(arrQueryKeys.settings, updated);
      setDraft({});
      toast.success('Settings saved.');
    },
    onError: (caught) => {
      toast.error(formatActionError(caught, 'Failed to save settings.'));
    },
  });

  function handleSave(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (!effective || !isDirty || saveMutation.isPending) return;
    saveMutation.mutate({
      preferLossless: effective.preferLossless,
      transcodeWavToFlac: effective.transcodeWavToFlac,
      defaultLrcMode: effective.defaultLrcMode,
    });
  }

  return (
    <ArrSettingsShell
      integrations={effective?.integrations ?? []}
      paths={
        effective
          ? [
              {
                id: 'asmr-dir',
                label: 'ASMR Library Directory',
                envVar: 'ASMR_DIR',
                path: effective.libraryPath,
              },
              {
                id: 'doujinshi-dir',
                label: 'Doujinshi Export Directory',
                envVar: 'DOUJINSHI_DIR',
                path: effective.doujinshiPath,
              },
            ]
          : []
      }
      loading={settingsQuery.isFetching}
      saving={saveMutation.isPending}
      hasData={effective !== null}
      isDirty={isDirty}
      error={
        settingsQuery.error
          ? formatActionError(settingsQuery.error, 'Failed to load settings.')
          : null
      }
      onRefresh={() => {
        setDraft({});
        void settingsQuery.refetch();
      }}
      onSubmit={handleSave}
      preferencesTitle="Audio Pipeline Preferences"
    >
      {effective ? (
        <>
          <div className="grid grid-cols-1 gap-4 sm:grid-cols-2">
            <ToggleSwitch
              id="prefer-lossless"
              label="Prefer lossless releases"
              checked={effective.preferLossless}
              disabled={saveMutation.isPending}
              onChange={(checked) =>
                setDraft((current) => ({ ...current, preferLossless: checked }))
              }
            />

            <ToggleSwitch
              id="transcode-wav-to-flac"
              label="Transcode WAV to FLAC"
              checked={effective.transcodeWavToFlac}
              disabled={saveMutation.isPending}
              onChange={(checked) =>
                setDraft((current) => ({ ...current, transcodeWavToFlac: checked }))
              }
            />
          </div>

          <div className="max-w-sm">
            <label
              htmlFor="default-lrc-mode"
              className="mb-1 block text-xs font-medium text-slate-400"
            >
              Default LRC Mode
            </label>
            <select
              id="default-lrc-mode"
              disabled={saveMutation.isPending}
              value={effective.defaultLrcMode}
              onChange={(event) =>
                setDraft((current) => ({
                  ...current,
                  defaultLrcMode: event.target.value as 'en-only' | 'bilingual',
                }))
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
