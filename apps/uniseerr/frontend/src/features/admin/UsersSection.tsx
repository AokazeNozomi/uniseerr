import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { useState } from 'react';
import { apiFetch, ApiError } from '../../core/api/client';
import { invalidateAdultScopedQueries } from '../../core/api/invalidate';
import type { UserProfile, UserRole } from '../../core/api/types';
import { LoadingState } from '../../core/ui/LoadingState';
import { QueryErrorBanner } from '../../core/ui/QueryErrorBanner';
import { useToast } from '../../core/ui/ToastProvider';

export function UsersSection() {
  const queryClient = useQueryClient();
  const { pushToast } = useToast();
  const [quotaDrafts, setQuotaDrafts] = useState<Record<string, string>>({});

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
    onSuccess: async (_data, variables) => {
      if ('quotaLimit' in variables.patch) {
        setQuotaDrafts((previous) => {
          const next = { ...previous };
          delete next[variables.id];
          return next;
        });
      }
      pushToast('User updated', 'success');
      const invalidations: Promise<unknown>[] = [
        queryClient.invalidateQueries({ queryKey: ['admin-users'] }),
      ];
      if ('allowAdult' in variables.patch) {
        invalidations.push(invalidateAdultScopedQueries(queryClient));
      }
      await Promise.all(invalidations);
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Unable to update user', 'error');
    },
  });

  if (usersQuery.isLoading) {
    return <LoadingState label="Loading users…" className="py-10" />;
  }

  if (usersQuery.isError) {
    return (
      <QueryErrorBanner
        error={usersQuery.error}
        fallbackMessage="Unable to load users."
        onRetry={() => void usersQuery.refetch()}
      />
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
                  disabled={updateMutation.isPending}
                  value={user.role}
                  onChange={(event) =>
                    updateMutation.mutate({
                      id: user.id,
                      patch: { role: event.target.value as UserRole },
                    })
                  }
                  className="rounded-lg border border-slate-700 bg-[#0b0f19] px-2.5 py-1 text-xs text-white disabled:opacity-50"
                >
                  <option value="user">User</option>
                  <option value="admin">Admin</option>
                </select>
              </td>
              <td className="px-4 py-3">
                <input
                  type="checkbox"
                  aria-label={`Allow adult for ${user.username}`}
                  disabled={updateMutation.isPending}
                  checked={user.allowAdult}
                  onChange={(event) =>
                    updateMutation.mutate({
                      id: user.id,
                      patch: { allowAdult: event.target.checked },
                    })
                  }
                  className="h-4 w-4 accent-rose-500 disabled:opacity-50"
                />
              </td>
              <td className="px-4 py-3">
                <input
                  type="checkbox"
                  aria-label={`Auto-approve for ${user.username}`}
                  disabled={updateMutation.isPending}
                  checked={user.autoApprove}
                  onChange={(event) =>
                    updateMutation.mutate({
                      id: user.id,
                      patch: { autoApprove: event.target.checked },
                    })
                  }
                  className="h-4 w-4 accent-indigo-500 disabled:opacity-50"
                />
              </td>
              <td className="px-4 py-3">
                <input
                  type="number"
                  min={0}
                  aria-label={`Quota for ${user.username}`}
                  disabled={updateMutation.isPending}
                  value={quotaDrafts[user.id] ?? String(user.quotaLimit)}
                  onChange={(event) =>
                    setQuotaDrafts((previous) => ({ ...previous, [user.id]: event.target.value }))
                  }
                  onBlur={(event) => {
                    const raw = event.target.value.trim();
                    if (!/^\d+$/.test(raw)) {
                      setQuotaDrafts((previous) => {
                        const next = { ...previous };
                        delete next[user.id];
                        return next;
                      });
                      return;
                    }
                    const value = Number(raw);
                    if (value !== user.quotaLimit) {
                      updateMutation.mutate({ id: user.id, patch: { quotaLimit: value } });
                    } else {
                      setQuotaDrafts((previous) => {
                        const next = { ...previous };
                        delete next[user.id];
                        return next;
                      });
                    }
                  }}
                  className="w-20 rounded-lg border border-slate-700 bg-[#0b0f19] px-2.5 py-1 text-xs text-white disabled:opacity-50"
                />
              </td>
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}
