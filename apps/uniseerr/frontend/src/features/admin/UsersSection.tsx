import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { Loader2 } from 'lucide-react';
import { apiFetch, ApiError } from '../../core/api/client';
import type { UserProfile, UserRole } from '../../core/api/types';
import { useToast } from '../../core/ui/ToastProvider';

export function UsersSection() {
  const queryClient = useQueryClient();
  const { pushToast } = useToast();

  const usersQuery = useQuery({
    queryKey: ['admin-users'],
    queryFn: () => apiFetch<{ items: UserProfile[] }>('/api/v1/users'),
  });

  const updateMutation = useMutation({
    mutationFn: ({ id, patch }: { id: string; patch: Partial<UserProfile> }) =>
      apiFetch<UserProfile>(`/api/v1/users/${encodeURIComponent(id)}`, {
        method: 'PATCH',
        body: JSON.stringify(patch),
      }),
    onSuccess: async () => {
      pushToast('User updated', 'success');
      await queryClient.invalidateQueries({ queryKey: ['admin-users'] });
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Unable to update user', 'error');
    },
  });

  if (usersQuery.isLoading) {
    return (
      <div className="flex items-center justify-center py-10 text-slate-400">
        <Loader2 className="mr-2 h-5 w-5 animate-spin text-indigo-400" />
        Loading users…
      </div>
    );
  }

  const users = usersQuery.data?.items ?? [];

  return (
    <div className="overflow-x-auto rounded-2xl border border-slate-800/90 bg-[#141c2f]">
      <table className="w-full min-w-[640px] text-left text-sm">
        <thead className="border-b border-slate-800 bg-[#0f1524] text-xs uppercase tracking-wider text-slate-400">
          <tr>
            <th className="px-4 py-3">User</th>
            <th className="px-4 py-3">Role</th>
            <th className="px-4 py-3">Allow Adult (18+)</th>
            <th className="px-4 py-3">Auto-Approve</th>
            <th className="px-4 py-3">Quota</th>
          </tr>
        </thead>
        <tbody className="divide-y divide-slate-800/80">
          {users.map((user) => (
            <tr key={user.id} className="hover:bg-slate-900/40">
              <td className="px-4 py-3">
                <p className="font-medium text-white">{user.displayName || user.username}</p>
                {user.email || (user.displayName && user.displayName !== user.username) ? (
                  <p className="text-xs text-slate-400">{user.email || user.username}</p>
                ) : null}
              </td>
              <td className="px-4 py-3">
                <select
                  aria-label={`Role for ${user.username}`}
                  value={user.role}
                  onChange={(event) =>
                    updateMutation.mutate({
                      id: user.id,
                      patch: { role: event.target.value as UserRole },
                    })
                  }
                  className="rounded-lg border border-slate-700 bg-[#0b0f19] px-2.5 py-1 text-xs text-white"
                >
                  <option value="user">User</option>
                  <option value="admin">Admin</option>
                </select>
              </td>
              <td className="px-4 py-3">
                <input
                  type="checkbox"
                  aria-label={`Allow adult for ${user.username}`}
                  checked={user.allowAdult}
                  onChange={(event) =>
                    updateMutation.mutate({
                      id: user.id,
                      patch: { allowAdult: event.target.checked },
                    })
                  }
                  className="h-4 w-4 accent-rose-500"
                />
              </td>
              <td className="px-4 py-3">
                <input
                  type="checkbox"
                  aria-label={`Auto-approve for ${user.username}`}
                  checked={user.autoApprove}
                  onChange={(event) =>
                    updateMutation.mutate({
                      id: user.id,
                      patch: { autoApprove: event.target.checked },
                    })
                  }
                  className="h-4 w-4 accent-indigo-500"
                />
              </td>
              <td className="px-4 py-3">
                <input
                  type="number"
                  min={0}
                  aria-label={`Quota for ${user.username}`}
                  defaultValue={user.quotaLimit}
                  onBlur={(event) => {
                    const value = Math.max(0, Number(event.target.value) || 0);
                    if (value !== user.quotaLimit) {
                      updateMutation.mutate({ id: user.id, patch: { quotaLimit: value } });
                    }
                  }}
                  className="w-20 rounded-lg border border-slate-700 bg-[#0b0f19] px-2.5 py-1 text-xs text-white"
                />
              </td>
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}
