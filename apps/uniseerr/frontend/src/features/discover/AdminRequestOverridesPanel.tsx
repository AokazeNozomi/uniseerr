import { useQuery } from '@tanstack/react-query';
import { queryKeys } from '../../core/api/queryKeys';
import type { RequestOptionsItem, UserProfile } from '../../core/api/types';
import { listUsers } from '../../core/api/users';

export interface AdminRequestOverrides {
  targetInstanceId: string;
  rootFolderOverride: string;
  qualityProfileOverride: string;
  tagsOverride: string;
  requestedByUserId: string;
}

export function AdminRequestOverridesPanel({
  currentUser,
  options,
  values,
  onChange,
}: {
  currentUser: UserProfile | null;
  options: RequestOptionsItem[];
  values: AdminRequestOverrides;
  onChange: (patch: Partial<AdminRequestOverrides>) => void;
}) {
  const adminUsersQuery = useQuery({
    queryKey: queryKeys.adminUsers,
    retry: false,
    queryFn: ({ signal }) => listUsers(signal),
  });

  const users = Array.isArray(adminUsersQuery.data?.items) ? adminUsersQuery.data.items : [];

  return (
    <div className="grid max-w-2xl gap-3 rounded-2xl border border-slate-800 bg-[#0b0f19]/80 p-4 sm:grid-cols-2">
      <div>
        <label
          htmlFor="adv-target-instance"
          className="mb-1 block text-xs font-medium text-slate-300"
        >
          Target Instance
        </label>
        <select
          id="adv-target-instance"
          value={values.targetInstanceId}
          onChange={(event) => onChange({ targetInstanceId: event.target.value })}
          className="w-full rounded-xl border border-slate-700 bg-[#141c2f] px-3 py-2 text-sm text-white focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
        >
          <option value="">Automatic default</option>
          {options.map((instance) => (
            <option key={instance.id} value={instance.id}>
              {instance.name} ({instance.kind}
              {instance.is4k ? ', 4K' : ''})
            </option>
          ))}
        </select>
      </div>

      <div>
        <label
          htmlFor="adv-root-folder"
          className="mb-1 block text-xs font-medium text-slate-300"
        >
          Root Folder Override
        </label>
        <input
          id="adv-root-folder"
          value={values.rootFolderOverride}
          onChange={(event) => onChange({ rootFolderOverride: event.target.value })}
          placeholder="/movies/custom"
          className="w-full rounded-xl border border-slate-700 bg-[#141c2f] px-3 py-2 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
        />
      </div>

      <div>
        <label
          htmlFor="adv-quality-profile"
          className="mb-1 block text-xs font-medium text-slate-300"
        >
          Quality Profile ID
        </label>
        <input
          id="adv-quality-profile"
          value={values.qualityProfileOverride}
          onChange={(event) => onChange({ qualityProfileOverride: event.target.value })}
          placeholder="Default profile"
          className="w-full rounded-xl border border-slate-700 bg-[#141c2f] px-3 py-2 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
        />
      </div>

      <div>
        <label htmlFor="adv-tags" className="mb-1 block text-xs font-medium text-slate-300">
          Tags
        </label>
        <input
          id="adv-tags"
          value={values.tagsOverride}
          onChange={(event) => onChange({ tagsOverride: event.target.value })}
          placeholder="vip, remux"
          className="w-full rounded-xl border border-slate-700 bg-[#141c2f] px-3 py-2 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
        />
      </div>

      <div className="sm:col-span-2">
        <label
          htmlFor="adv-requested-by"
          className="mb-1 block text-xs font-medium text-slate-300"
        >
          Request on behalf of
        </label>
        <select
          id="adv-requested-by"
          value={values.requestedByUserId}
          onChange={(event) => onChange({ requestedByUserId: event.target.value })}
          className="w-full rounded-xl border border-slate-700 bg-[#141c2f] px-3 py-2 text-sm text-white focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
        >
          <option value="">Myself ({currentUser?.username ?? 'admin'})</option>
          {users
            .filter((user) => user.enabled && user.id !== currentUser?.id)
            .map((user) => (
              <option key={user.id} value={user.id}>
                {user.displayName ? `${user.displayName} (${user.username})` : user.username}
              </option>
            ))}
        </select>
      </div>
    </div>
  );
}
