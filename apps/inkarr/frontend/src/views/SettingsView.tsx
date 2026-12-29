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
import type { InkarrSettings, UpdateSettingsInput } from '../api/types';

const MONITOR_CADENCE_OPTIONS: ReadonlyArray<{ value: number; label: string }> = [
  { value: 0, label: 'Disabled (0)' },
  { value: 3, label: 'Every 3 days' },
  { value: 7, label: 'Weekly (7 days)' },
  { value: 14, label: 'Biweekly (14 days)' },
  { value: 30, label: 'Monthly (30 days)' },
];

export function SettingsView() {
  const queryClient = useQueryClient();
  const toast = useToast();
  const [draft, setDraft] = useState<UpdateSettingsInput>({});

  const settingsQuery = useQuery({
    queryKey: arrQueryKeys.settings,
    queryFn: ({ signal }) => api.getSettings(signal),
  });

  const saved = settingsQuery.data ?? null;
  const effective: InkarrSettings | null = saved ? { ...saved, ...draft } : null;

  const isDirty = Boolean(
    saved &&
      effective &&
      (effective.autoHydrateAniList !== saved.autoHydrateAniList ||
        effective.chapterMonitorIntervalDays !== saved.chapterMonitorIntervalDays ||
        effective.autoMonitorManga !== saved.autoMonitorManga),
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
    if (!saved || !effective || !isDirty || saveMutation.isPending) return;
    const updates: UpdateSettingsInput = {};
    if (effective.autoHydrateAniList !== saved.autoHydrateAniList) {
      updates.autoHydrateAniList = effective.autoHydrateAniList;
    }
    if (effective.chapterMonitorIntervalDays !== saved.chapterMonitorIntervalDays) {
      updates.chapterMonitorIntervalDays = effective.chapterMonitorIntervalDays;
    }
    if (effective.autoMonitorManga !== saved.autoMonitorManga) {
      updates.autoMonitorManga = effective.autoMonitorManga;
    }
    saveMutation.mutate(updates);
  }

  return (
    <ArrSettingsShell
      integrations={effective?.integrations ?? []}
      paths={
        effective
          ? [
              {
                id: 'manga-dir',
                label: 'Manga Library Directory',
                envVar: 'MANGA_DIR',
                path: effective.mangaPath,
              },
              {
                id: 'doujinshi-dir',
                label: 'Doujinshi Library Directory',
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
      preferencesTitle="Library Pipeline Preferences"
    >
      <div className="grid grid-cols-1 gap-4">
        <ToggleSwitch
          label="Automatically fetch AniList metadata"
          checked={effective?.autoHydrateAniList ?? true}
          disabled={saveMutation.isPending}
          onChange={(checked) =>
            setDraft((current) => ({ ...current, autoHydrateAniList: checked }))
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
            value={String(effective?.chapterMonitorIntervalDays ?? 7)}
            disabled={saveMutation.isPending}
            onChange={(event) => {
              const parsed = Number.parseInt(event.target.value, 10);
              setDraft((current) => ({ ...current, chapterMonitorIntervalDays: parsed }));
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
          checked={effective?.autoMonitorManga ?? false}
          disabled={saveMutation.isPending}
          onChange={(checked) =>
            setDraft((current) => ({ ...current, autoMonitorManga: checked }))
          }
        />
      </div>
    </ArrSettingsShell>
  );
}
