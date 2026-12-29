import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { Loader2, Search, Users, X } from 'lucide-react';
import { useMemo, useRef, useState } from 'react';
import { useAuth } from '../../app/AuthGate';
import { ApiError } from '../../core/api/client';
import { invalidateAdultPolicy } from '../../core/api/invalidate';
import { queryKeys } from '../../core/api/queryKeys';
import type { UserProfile, UserRole } from '../../core/api/types';
import { listUsers, updateUser } from '../../core/api/users';
import { ToggleSwitch, useDebouncedValue, useToast } from '@uniseerr/arr-ui/primitives';
import { EmptyState } from '../../core/ui/EmptyState';
import { LoadingState } from '../../core/ui/LoadingState';
import { QueryErrorBanner } from '../../core/ui/QueryErrorBanner';

export function UsersSection() {
  const auth = useAuth();
  const queryClient = useQueryClient();
  const { pushToast } = useToast();
  const [searchInput, setSearchInput] = useState('');
  const debouncedSearch = useDebouncedValue(searchInput, 150);
  const [quotaDrafts, setQuotaDrafts] = useState<Record<string, string>>({});
  const [quotaErrors, setQuotaErrors] = useState<Record<string, string>>({});
  const [pendingUserIds, setPendingUserIds] = useState<ReadonlySet<string>>(() => new Set());
  const failedQuotaDraftsRef = useRef<Record<string, string>>({});
  const submittingUserIdsRef = useRef<Set<string>>(new Set());

  const usersQuery = useQuery({
    queryKey: queryKeys.adminUsers,
    queryFn: ({ signal }) => listUsers(signal),
  });

  const updateMutation = useMutation({
    mutationFn: ({ id, patch }: { id: string; patch: Partial<UserProfile> }) =>
      updateUser(id, patch),
    onMutate: ({ id }) => {
      submittingUserIdsRef.current.add(id);
      setPendingUserIds((previous) => {
        const next = new Set(previous);
        next.add(id);
        return next;
      });
    },
    onSuccess: async (_data, variables) => {
      if ('quotaLimit' in variables.patch) {
        delete failedQuotaDraftsRef.current[variables.id];
        setQuotaDrafts((previous) => {
          const next = { ...previous };
          delete next[variables.id];
          return next;
        });
        setQuotaErrors((previous) => {
          const next = { ...previous };
          delete next[variables.id];
          return next;
        });
      }
      pushToast('User updated', 'success');
      const invalidations: Promise<unknown>[] = [
        queryClient.invalidateQueries({ queryKey: queryKeys.adminUsers }),
      ];
      if ('allowAdult' in variables.patch) {
        invalidations.push(invalidateAdultPolicy(queryClient));
      } else if (variables.id === auth.user?.id) {
        invalidations.push(queryClient.invalidateQueries({ queryKey: queryKeys.authStatus }));
      }
      await Promise.all(invalidations);
    },
    onError: (error, variables) => {
      if ('quotaLimit' in variables.patch && variables.patch.quotaLimit !== undefined) {
        failedQuotaDraftsRef.current[variables.id] = String(variables.patch.quotaLimit);
      }
      pushToast(error instanceof ApiError ? error.message : 'Unable to update user', 'error');
    },
    onSettled: (_data, _error, variables) => {
      submittingUserIdsRef.current.delete(variables.id);
      setPendingUserIds((previous) => {
        if (!previous.has(variables.id)) {
          return previous;
        }
        const next = new Set(previous);
        next.delete(variables.id);
        return next;
      });
    },
  });

  const users = useMemo(
    () => (Array.isArray(usersQuery.data?.items) ? usersQuery.data.items : []),
    [usersQuery.data],
  );

  const filteredUsers = useMemo(() => {
    const normalized = debouncedSearch.trim().toLowerCase();
    if (!normalized) {
      return users;
    }
    return users.filter((user) =>
      [user.username, user.displayName ?? '', user.email ?? '', user.role]
        .join(' ')
        .toLowerCase()
        .includes(normalized),
    );
  }, [users, debouncedSearch]);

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

  const clearQuotaError = (userId: string) => {
    setQuotaErrors((previous) => {
      if (!(userId in previous)) {
        return previous;
      }
      const next = { ...previous };
      delete next[userId];
      return next;
    });
  };

  const commitQuota = (user: UserProfile, rawValue: string) => {
    if (submittingUserIdsRef.current.has(user.id)) {
      return;
    }
    const raw = rawValue.trim();
    if (raw.length === 0) {
      delete failedQuotaDraftsRef.current[user.id];
      setQuotaDrafts((previous) => {
        const next = { ...previous };
        delete next[user.id];
        return next;
      });
      clearQuotaError(user.id);
      return;
    }
    const value = Number(raw);
    if (!/^\d+$/.test(raw) || !Number.isSafeInteger(value)) {
      setQuotaErrors((previous) => ({
        ...previous,
        [user.id]: 'Quota must be a non-negative integer.',
      }));
      return;
    }
    clearQuotaError(user.id);
    if (value !== user.quotaLimit) {
      if (failedQuotaDraftsRef.current[user.id] === String(value)) {
        return;
      }
      updateMutation.mutate({ id: user.id, patch: { quotaLimit: value } });
    } else {
      delete failedQuotaDraftsRef.current[user.id];
      setQuotaDrafts((previous) => {
        const next = { ...previous };
        delete next[user.id];
        return next;
      });
    }
  };

  return (
    <div className="space-y-4">
      <div className="relative max-w-sm">
        <Search
          className="pointer-events-none absolute top-1/2 left-3 h-4 w-4 -translate-y-1/2 text-slate-500"
          aria-hidden="true"
        />
        <input
          type="search"
          value={searchInput}
          onChange={(event) => setSearchInput(event.target.value)}
          placeholder="Search users…"
          aria-label="Search users"
          className="w-full rounded-xl border border-slate-700 bg-[#141c2f] py-2 pr-8 pl-9 text-sm text-white placeholder-slate-400 transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
        />
        {searchInput ? (
          <button
            type="button"
            onClick={() => setSearchInput('')}
            aria-label="Clear user search"
            className="absolute top-1/2 right-2 -translate-y-1/2 rounded p-1 text-slate-400 hover:text-white"
          >
            <X className="h-3.5 w-3.5" aria-hidden="true" />
          </button>
        ) : null}
      </div>

      {filteredUsers.length === 0 ? (
        <EmptyState
          icon={Users}
          title={users.length === 0 ? 'No users found' : 'No matching users'}
          description={
            users.length === 0
              ? 'Users will appear here after signing in.'
              : 'Try another search query.'
          }
          action={
            users.length > 0 ? (
              <button
                type="button"
                onClick={() => setSearchInput('')}
                className="rounded-xl border border-slate-700 bg-slate-900/70 px-4 py-2 text-xs font-semibold text-slate-200 hover:bg-slate-800"
              >
                Clear search
              </button>
            ) : undefined
          }
        />
      ) : (
        <div className="overflow-x-auto rounded-2xl border border-slate-800/90 bg-[#141c2f]">
          <table className="w-full min-w-[740px] text-left text-sm">
            <thead className="border-b border-slate-800 bg-[#0f1524] text-xs uppercase tracking-wider text-slate-400">
              <tr>
                <th className="px-4 py-3">User</th>
                <th className="px-4 py-3">Role</th>
                <th className="px-4 py-3">Enabled</th>
                <th className="px-4 py-3">Allow Adult (18+)</th>
                <th className="px-4 py-3">Auto-Approve</th>
                <th className="px-4 py-3">Quota</th>
              </tr>
            </thead>
            <tbody className="divide-y divide-slate-800/80">
              {filteredUsers.map((user) => {
                const rowPending = pendingUserIds.has(user.id);
                return (
                  <tr key={user.id} className="hover:bg-slate-900/40">
                    <td className="px-4 py-3">
                      <div className="flex items-center gap-2">
                        <div className="min-w-0">
                          <p className="font-medium text-white">
                            {user.displayName || user.username}
                          </p>
                          {user.email || (user.displayName && user.displayName !== user.username) ? (
                            <p className="text-xs text-slate-400">{user.email || user.username}</p>
                          ) : null}
                        </div>
                        {rowPending ? (
                          <Loader2
                            className="h-3.5 w-3.5 shrink-0 animate-spin text-sky-400"
                            aria-label={`Saving ${user.username}`}
                          />
                        ) : null}
                      </div>
                    </td>
                    <td className="px-4 py-3">
                      <select
                        aria-label={`Role for ${user.username}`}
                        disabled={rowPending}
                        value={user.role}
                        onChange={(event) =>
                          updateMutation.mutate({
                            id: user.id,
                            patch: { role: event.target.value as UserRole },
                          })
                        }
                        className="rounded-lg border border-slate-700 bg-[#0b0f19] px-2.5 py-1 text-xs text-white transition focus:border-sky-500 focus:outline-none disabled:opacity-50"
                      >
                        <option value="user">User</option>
                        <option value="admin">Admin</option>
                      </select>
                    </td>
                    <td className="px-4 py-3">
                      <ToggleSwitch
                        size="sm"
                        label={`Enabled for ${user.username}`}
                        disabled={rowPending}
                        checked={user.enabled}
                        onChange={(nextChecked) =>
                          updateMutation.mutate({
                            id: user.id,
                            patch: { enabled: nextChecked },
                          })
                        }
                      />
                    </td>
                    <td className="px-4 py-3">
                      <ToggleSwitch
                        size="sm"
                        label={`Allow adult for ${user.username}`}
                        disabled={rowPending}
                        checked={user.allowAdult}
                        onChange={(nextChecked) =>
                          updateMutation.mutate({
                            id: user.id,
                            patch: { allowAdult: nextChecked },
                          })
                        }
                      />
                    </td>
                    <td className="px-4 py-3">
                      <ToggleSwitch
                        size="sm"
                        label={`Auto-approve for ${user.username}`}
                        disabled={rowPending}
                        checked={user.autoApprove}
                        onChange={(nextChecked) =>
                          updateMutation.mutate({
                            id: user.id,
                            patch: { autoApprove: nextChecked },
                          })
                        }
                      />
                    </td>
                    <td className="px-4 py-3">
                      <div className="flex items-center gap-1.5">
                        <span className="text-xs text-slate-400 tabular-nums">
                          {user.quotaUsed ?? 0} /
                        </span>
                        <input
                          type="number"
                          min={0}
                          aria-label={`Quota for ${user.username}`}
                          disabled={rowPending}
                          value={quotaDrafts[user.id] ?? String(user.quotaLimit)}
                          onChange={(event) => {
                            delete failedQuotaDraftsRef.current[user.id];
                            setQuotaDrafts((previous) => ({
                              ...previous,
                              [user.id]: event.target.value,
                            }));
                            clearQuotaError(user.id);
                          }}
                          onKeyDown={(event) => {
                            if (event.key === 'Enter') {
                              event.preventDefault();
                              commitQuota(user, event.currentTarget.value);
                            }
                          }}
                          onBlur={(event) => commitQuota(user, event.target.value)}
                          className="w-16 rounded-lg border border-slate-700 bg-[#0b0f19] px-2 py-1 text-xs text-white transition focus:border-sky-500 focus:outline-none disabled:opacity-50"
                        />
                      </div>
                      {quotaErrors[user.id] ? (
                        <p role="alert" className="mt-1 text-xs text-rose-300">
                          {quotaErrors[user.id]}
                        </p>
                      ) : null}
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
      )}
    </div>
  );
}
