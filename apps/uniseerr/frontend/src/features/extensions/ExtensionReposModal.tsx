import { useMutation, useQueryClient } from '@tanstack/react-query';
import { Loader2, Plus, RefreshCw, Trash2 } from 'lucide-react';
import { useState, type FormEvent } from 'react';
import { ApiError } from '../../core/api/client';
import {
  addExtensionRepo,
  deleteExtensionRepo,
  syncExtensionRepo,
} from '../../core/api/extensions';
import { invalidateExtensionQueries } from '../../core/api/invalidate';
import type { ExtensionRepo } from '../../core/api/types';
import { Badge } from '../../core/ui/Badge';
import { ConfirmDialog } from '../../core/ui/ConfirmDialog';
import { ModalDialog } from '../../core/ui/ModalDialog';
import { useToast } from '../../core/ui/ToastProvider';

function formatSyncTime(value: string | undefined): string {
  if (!value) {
    return 'Never synced';
  }
  const date = new Date(value);
  if (Number.isNaN(date.getTime())) {
    return 'Synced';
  }
  return date.toLocaleString();
}

export function ExtensionReposModal({
  open,
  repos,
  onClose,
}: {
  open: boolean;
  repos: ExtensionRepo[];
  onClose: () => void;
}) {
  const queryClient = useQueryClient();
  const { pushToast } = useToast();

  const [showAddForm, setShowAddForm] = useState(false);
  const [name, setName] = useState('');
  const [url, setUrl] = useState('');
  const [addError, setAddError] = useState<string | null>(null);
  const [syncingIds, setSyncingIds] = useState<ReadonlySet<string>>(() => new Set());
  const [pendingDelete, setPendingDelete] = useState<ExtensionRepo | null>(null);

  const addMutation = useMutation({
    mutationFn: () => {
      const trimmedName = name.trim();
      return addExtensionRepo({
        ...(trimmedName ? { name: trimmedName } : {}),
        url: url.trim(),
      });
    },
    onSuccess: async (repo) => {
      if (repo.syncError) {
        pushToast(`Added "${repo.name}", but sync failed: ${repo.syncError}`, 'error');
      } else if (typeof repo.synced === 'number') {
        pushToast(
          `Added "${repo.name}" (${repo.synced} ${repo.synced === 1 ? 'extension' : 'extensions'})`,
          'success',
        );
      } else {
        pushToast(`Added repository "${repo.name}"`, 'success');
      }
      setName('');
      setUrl('');
      setAddError(null);
      setShowAddForm(false);
      await invalidateExtensionQueries(queryClient);
    },
    onError: (error) => {
      setAddError(error instanceof ApiError ? error.message : 'Unable to add repository.');
    },
  });

  const syncMutation = useMutation({
    mutationFn: (repoId: string) => syncExtensionRepo(repoId),
    onMutate: (repoId) => {
      setSyncingIds((current) => {
        const next = new Set(current);
        next.add(repoId);
        return next;
      });
    },
    onSuccess: async (result) => {
      pushToast(`Synced "${result.repo.name}" (${result.synced} entries)`, 'success');
      await invalidateExtensionQueries(queryClient);
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Repository sync failed.', 'error');
    },
    onSettled: (_data, _error, repoId) => {
      setSyncingIds((current) => {
        if (!current.has(repoId)) {
          return current;
        }
        const next = new Set(current);
        next.delete(repoId);
        return next;
      });
    },
  });

  const deleteMutation = useMutation({
    mutationFn: (repoId: string) => deleteExtensionRepo(repoId),
    onSuccess: async (_data, repoId) => {
      const deletedName = pendingDelete?.id === repoId ? pendingDelete.name : 'Repository';
      pushToast(`Deleted "${deletedName}"`, 'success');
      setPendingDelete(null);
      await invalidateExtensionQueries(queryClient);
    },
    onError: (error) => {
      pushToast(
        error instanceof ApiError ? error.message : 'Unable to delete repository.',
        'error',
      );
    },
  });

  function handleAddSubmit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    setAddError(null);
    if (!url.trim()) {
      setAddError('HTTPS repository URL is required.');
      return;
    }
    addMutation.mutate();
  }

  return (
    <>
      <ModalDialog
        open={open}
        title="Extension Repositories"
        onClose={onClose}
        dismissible={!pendingDelete}
        maxWidthClass="max-w-2xl"
      >
        <div className="space-y-4">
          <div className="flex items-center justify-between gap-3">
            <span className="text-xs text-slate-400">
              {repos.length} {repos.length === 1 ? 'repository' : 'repositories'}
            </span>
            <button
              type="button"
              onClick={() => {
                setAddError(null);
                setShowAddForm((current) => !current);
              }}
              className="inline-flex items-center gap-1.5 rounded-xl bg-sky-600 px-3.5 py-2 text-xs font-semibold text-white transition hover:bg-sky-500"
            >
              <Plus className="h-3.5 w-3.5" aria-hidden="true" />
              Add Repo
            </button>
          </div>

          {showAddForm ? (
            <form
              onSubmit={handleAddSubmit}
              className="space-y-3 rounded-2xl border border-slate-700/80 bg-[#0b0f19] p-4"
            >
              {addError ? (
                <p role="alert" className="text-xs text-rose-300">
                  {addError}
                </p>
              ) : null}
              <div className="grid gap-3 sm:grid-cols-2">
                <div>
                  <label htmlFor="repo-name" className="mb-1 block text-xs font-medium text-slate-300">
                    Name (optional — auto-detected)
                  </label>
                  <input
                    id="repo-name"
                    type="text"
                    value={name}
                    onChange={(event) => setName(event.target.value)}
                    placeholder="Auto-detected from index"
                    className="w-full rounded-xl border border-slate-700 bg-[#141c2f] px-3 py-2 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
                  />
                </div>
                <div>
                  <label htmlFor="repo-url" className="mb-1 block text-xs font-medium text-slate-300">
                    Index URL
                  </label>
                  <input
                    id="repo-url"
                    type="url"
                    value={url}
                    onChange={(event) => setUrl(event.target.value)}
                    placeholder="https://example.org/extensions/index.json"
                    className="w-full rounded-xl border border-slate-700 bg-[#141c2f] px-3 py-2 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
                  />
                </div>
              </div>
              <div className="flex justify-end gap-2">
                <button
                  type="button"
                  onClick={() => {
                    setShowAddForm(false);
                    setAddError(null);
                  }}
                  className="rounded-xl border border-slate-700 px-3 py-1.5 text-xs font-medium text-slate-300 hover:bg-slate-800"
                >
                  Cancel
                </button>
                <button
                  type="submit"
                  disabled={addMutation.isPending}
                  className="inline-flex items-center gap-1.5 rounded-xl bg-sky-600 px-3.5 py-1.5 text-xs font-semibold text-white hover:bg-sky-500 disabled:opacity-50"
                >
                  {addMutation.isPending ? (
                    <Loader2 className="h-3.5 w-3.5 animate-spin" aria-hidden="true" />
                  ) : null}
                  Save Repository
                </button>
              </div>
            </form>
          ) : null}

          {repos.length === 0 ? (
            <p className="rounded-2xl border border-slate-800 bg-[#0b0f19] p-6 text-center text-sm text-slate-400">
              No repositories configured yet.
            </p>
          ) : (
            <ul className="space-y-2.5">
              {repos.map((repo) => {
                const isSyncing = syncingIds.has(repo.id);
                return (
                  <li
                    key={repo.id}
                    className="flex flex-col gap-3 rounded-2xl border border-slate-800 bg-[#0b0f19] p-4 sm:flex-row sm:items-center sm:justify-between"
                  >
                    <div className="min-w-0 space-y-1">
                      <div className="flex flex-wrap items-center gap-2">
                        <span className="truncate text-sm font-semibold text-white">
                          {repo.name}
                        </span>
                        <Badge tone="neutral">{repo.entryCount} entries</Badge>
                        {!repo.enabled ? <Badge tone="amber">Disabled</Badge> : null}
                      </div>
                      <p className="truncate font-mono text-xs text-slate-400">{repo.url}</p>
                      <p className="text-[11px] text-slate-500">
                        Last synced: {formatSyncTime(repo.lastSyncedAt)}
                      </p>
                      {repo.lastError ? (
                        <p className="text-xs text-rose-300">{repo.lastError}</p>
                      ) : null}
                    </div>
                    <div className="flex shrink-0 items-center gap-2">
                      <button
                        type="button"
                        disabled={isSyncing}
                        onClick={() => syncMutation.mutate(repo.id)}
                        className="inline-flex items-center gap-1.5 rounded-xl border border-slate-700 bg-[#141c2f] px-3 py-1.5 text-xs font-medium text-slate-200 transition hover:border-sky-400/50 hover:text-sky-200 disabled:opacity-50"
                      >
                        <RefreshCw
                          className={`h-3.5 w-3.5 ${isSyncing ? 'animate-spin' : ''}`}
                          aria-hidden="true"
                        />
                        Sync
                      </button>
                      <button
                        type="button"
                        aria-label={`Delete repository ${repo.name}`}
                        onClick={() => setPendingDelete(repo)}
                        className="rounded-xl border border-rose-500/35 bg-rose-500/10 p-1.5 text-rose-200 transition hover:bg-rose-500/20"
                      >
                        <Trash2 className="h-4 w-4" aria-hidden="true" />
                      </button>
                    </div>
                  </li>
                );
              })}
            </ul>
          )}
        </div>
      </ModalDialog>

      <ConfirmDialog
        open={Boolean(pendingDelete)}
        title={`Delete repository "${pendingDelete?.name ?? ''}"?`}
        description="Synced catalog entries from this repository will be removed. Already installed extensions remain untouched."
        confirmLabel="Delete"
        busy={deleteMutation.isPending}
        onCancel={() => setPendingDelete(null)}
        onConfirm={() => {
          if (pendingDelete) {
            deleteMutation.mutate(pendingDelete.id);
          }
        }}
      />
    </>
  );
}
