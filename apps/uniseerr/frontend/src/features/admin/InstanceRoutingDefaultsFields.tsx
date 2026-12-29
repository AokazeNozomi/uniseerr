import { RefreshCw } from 'lucide-react';
import type { InstanceOptions } from '../../core/api/types';
import type { InstanceFormValues } from './InstanceForm';

export function InstanceRoutingDefaultsFields({
  values,
  isScryer,
  isPending,
  fetchedOptions,
  fetchingOptions,
  fetchOptionsError,
  onFetchOptions,
  onChange,
}: {
  values: InstanceFormValues;
  isScryer: boolean;
  isPending: boolean;
  fetchedOptions?: InstanceOptions | null;
  fetchingOptions?: boolean;
  fetchOptionsError?: string | null;
  onFetchOptions?: () => void;
  onChange: (patch: Partial<InstanceFormValues>) => void;
}) {
  return (
    <div className="space-y-3 rounded-xl border border-slate-800 bg-[#0b0f19]/60 p-3.5">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <div>
          <h3 className="text-xs font-semibold uppercase tracking-wider text-slate-300">
            Routing Defaults
          </h3>
          <p className="text-xs text-slate-400">
            Load folders, quality profiles, tags, and libraries from this instance.
          </p>
        </div>
        <button
          type="button"
          disabled={fetchingOptions || isPending}
          onClick={onFetchOptions}
          className="inline-flex items-center gap-1.5 rounded-xl border border-slate-700 bg-[#141c2f] px-3 py-1.5 text-xs font-medium text-slate-200 transition hover:bg-slate-800 disabled:opacity-50"
        >
          <RefreshCw
            className={`h-3.5 w-3.5 text-sky-300 ${fetchingOptions ? 'animate-spin' : ''}`}
            aria-hidden="true"
          />
          {fetchingOptions ? 'Fetching…' : 'Fetch Options'}
        </button>
      </div>

      {fetchOptionsError ? (
        <p role="alert" className="text-xs text-rose-300">
          {fetchOptionsError}
        </p>
      ) : null}

      <div className="grid gap-3 md:grid-cols-2">
        {isScryer ? (
          <div>
            <label
              htmlFor="instance-default-library"
              className="mb-1 block text-xs font-medium text-slate-300"
            >
              Default Library
            </label>
            {fetchedOptions?.libraries && fetchedOptions.libraries.length > 0 ? (
              <select
                id="instance-default-library"
                value={values.defaultScryerLibraryId}
                onChange={(event) => onChange({ defaultScryerLibraryId: event.target.value })}
                className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
              >
                <option value="">Use instance default</option>
                {fetchedOptions.libraries.map((lib) => (
                  <option key={lib.id} value={lib.id}>
                    {lib.name}
                  </option>
                ))}
              </select>
            ) : (
              <input
                id="instance-default-library"
                value={values.defaultScryerLibraryId}
                onChange={(event) => onChange({ defaultScryerLibraryId: event.target.value })}
                placeholder="Library ID (optional)"
                className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white placeholder-slate-500 transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
              />
            )}
          </div>
        ) : (
          <div>
            <label
              htmlFor="instance-default-root-folder"
              className="mb-1 block text-xs font-medium text-slate-300"
            >
              Default Root Folder
            </label>
            {fetchedOptions?.rootFolders && fetchedOptions.rootFolders.length > 0 ? (
              <select
                id="instance-default-root-folder"
                value={values.defaultRootFolder}
                onChange={(event) => onChange({ defaultRootFolder: event.target.value })}
                className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
              >
                <option value="">Use first available</option>
                {fetchedOptions.rootFolders.map((folder) => (
                  <option key={folder.path} value={folder.path}>
                    {folder.path}
                  </option>
                ))}
              </select>
            ) : (
              <input
                id="instance-default-root-folder"
                value={values.defaultRootFolder}
                onChange={(event) => onChange({ defaultRootFolder: event.target.value })}
                placeholder="/movies"
                className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white placeholder-slate-500 transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
              />
            )}
          </div>
        )}

        <div>
          <label
            htmlFor="instance-default-quality-profile"
            className="mb-1 block text-xs font-medium text-slate-300"
          >
            Default Quality Profile
          </label>
          {fetchedOptions?.qualityProfiles && fetchedOptions.qualityProfiles.length > 0 ? (
            <select
              id="instance-default-quality-profile"
              value={
                isScryer ? values.defaultScryerQualityProfileId : values.defaultQualityProfileId
              }
              onChange={(event) =>
                onChange(
                  isScryer
                    ? { defaultScryerQualityProfileId: event.target.value }
                    : { defaultQualityProfileId: event.target.value },
                )
              }
              className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
            >
              <option value="">Use default</option>
              {fetchedOptions.qualityProfiles.map((profile) => (
                <option key={String(profile.id)} value={String(profile.id)}>
                  {profile.name}
                </option>
              ))}
            </select>
          ) : (
            <input
              id="instance-default-quality-profile"
              value={
                isScryer ? values.defaultScryerQualityProfileId : values.defaultQualityProfileId
              }
              onChange={(event) =>
                onChange(
                  isScryer
                    ? { defaultScryerQualityProfileId: event.target.value }
                    : { defaultQualityProfileId: event.target.value },
                )
              }
              placeholder={isScryer ? 'Profile ID' : 'Profile ID (numeric)'}
              className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white placeholder-slate-500 transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
            />
          )}
        </div>

        <div className="md:col-span-2">
          <label
            htmlFor="instance-default-tags"
            className="mb-1 block text-xs font-medium text-slate-300"
          >
            Default Tags
          </label>
          <input
            id="instance-default-tags"
            value={values.defaultTags}
            onChange={(event) => onChange({ defaultTags: event.target.value })}
            placeholder="anime, requested (comma-separated)"
            className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white placeholder-slate-500 transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
          />
          {fetchedOptions?.tags && fetchedOptions.tags.length > 0 ? (
            <p className="mt-1 text-[11px] text-slate-400">
              Available: {fetchedOptions.tags.map((tag) => tag.label).join(', ')}
            </p>
          ) : null}
        </div>
      </div>
    </div>
  );
}
