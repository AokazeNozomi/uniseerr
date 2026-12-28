import { useState, type FormEvent } from 'react';
import { ChevronDown, ChevronRight, Plus, RefreshCw, Trash2 } from 'lucide-react';
import type { ArrExtensionRepo } from './api';
import { ConfirmDialog, Modal } from './ui';

export interface ExtensionReposSectionProps {
  repos: ArrExtensionRepo[];
  repoName: string;
  repoUrl: string;
  repoEcosystem: string;
  addingRepo: boolean;
  repoUrlPlaceholder: string;
  hasEcosystems: boolean;
  ecosystems?: readonly string[];
  isBusy: (id: string) => boolean;
  onRepoNameChange: (value: string) => void;
  onRepoUrlChange: (value: string) => void;
  onRepoEcosystemChange: (value: string) => void;
  onAddRepo: (event: FormEvent<HTMLFormElement>) => Promise<boolean> | boolean | void;
  onSyncRepo: (repo: ArrExtensionRepo) => void;
  onDeleteRepo: (repo: ArrExtensionRepo) => void;
}

export function ExtensionReposSection({
  repos,
  repoName,
  repoUrl,
  repoEcosystem,
  addingRepo,
  repoUrlPlaceholder,
  hasEcosystems,
  ecosystems,
  isBusy,
  onRepoNameChange,
  onRepoUrlChange,
  onRepoEcosystemChange,
  onAddRepo,
  onSyncRepo,
  onDeleteRepo,
}: ExtensionReposSectionProps) {
  const [expanded, setExpanded] = useState(false);
  const [addModalOpen, setAddModalOpen] = useState(false);
  const [pendingDelete, setPendingDelete] = useState<ArrExtensionRepo | null>(null);

  async function handleModalSubmit(event: FormEvent<HTMLFormElement>) {
    const added = await onAddRepo(event);
    if (added !== false) {
      setAddModalOpen(false);
      setExpanded(true);
    }
  }

  return (
    <section className="overflow-hidden rounded-xl border border-[#1F2638] bg-[#111520]">
      <div className="flex items-center justify-between gap-3 px-4 py-3">
        <button
          type="button"
          aria-expanded={expanded}
          onClick={() => setExpanded((current) => !current)}
          className="flex min-w-0 items-center gap-2 text-left text-sm font-semibold text-white hover:text-[var(--arr-accent-text)]"
        >
          {expanded ? (
            <ChevronDown className="h-4 w-4 shrink-0 text-slate-400" />
          ) : (
            <ChevronRight className="h-4 w-4 shrink-0 text-slate-400" />
          )}
          <span>Repositories</span>
          <span className="rounded-full bg-[#192033] px-2 py-0.5 text-[11px] font-medium text-slate-300 tabular-nums">
            {repos.length}
          </span>
        </button>

        <button
          type="button"
          onClick={() => setAddModalOpen(true)}
          className="inline-flex shrink-0 items-center gap-1.5 rounded-lg bg-[var(--arr-accent-btn-bg)] px-3 py-1.5 text-xs font-semibold text-[var(--arr-accent-btn-fg)] transition hover:bg-[var(--arr-accent-btn-hover)]"
        >
          <Plus className="h-3.5 w-3.5" />
          Add Repo
        </button>
      </div>

      {expanded ? (
        <div className="border-t border-[#1F2638] px-4 py-2">
          {repos.length === 0 ? (
            <p className="py-4 text-center text-xs text-slate-500">
              No extension repositories configured.
            </p>
          ) : (
            <ul className="divide-y divide-[#1A2030]">
              {repos.map((repo) => (
                <li key={repo.id} className="flex items-center justify-between gap-4 py-2.5">
                  <div className="min-w-0">
                    <div className="flex flex-wrap items-center gap-2">
                      <p className="truncate text-sm font-medium text-white">{repo.name}</p>
                      {hasEcosystems && repo.ecosystem ? (
                        <span className="rounded bg-[#192033] px-1.5 py-0.5 text-[11px] text-slate-300">
                          {repo.ecosystem}
                        </span>
                      ) : null}
                    </div>
                    <p className="truncate text-xs text-slate-400">{repo.indexUrl}</p>
                  </div>
                  <div className="flex shrink-0 items-center gap-2">
                    <button
                      type="button"
                      disabled={isBusy(repo.id)}
                      onClick={() => onSyncRepo(repo)}
                      aria-label={`Sync repository ${repo.name}`}
                      className="inline-flex items-center gap-1 rounded-lg border border-[#263049] px-2.5 py-1.5 text-xs text-slate-300 transition hover:border-[var(--arr-accent-border)] hover:bg-[var(--arr-accent-soft)] hover:text-[var(--arr-accent-text)] disabled:opacity-50"
                    >
                      <RefreshCw className="h-3.5 w-3.5" />
                      Sync
                    </button>
                    <button
                      type="button"
                      disabled={isBusy(repo.id)}
                      onClick={() => setPendingDelete(repo)}
                      aria-label={`Remove repository ${repo.name}`}
                      className="inline-flex items-center gap-1 rounded-lg border border-[#263049] px-2.5 py-1.5 text-xs text-slate-300 transition hover:border-rose-500/40 hover:bg-rose-500/10 hover:text-rose-200 disabled:opacity-50"
                    >
                      <Trash2 className="h-3.5 w-3.5" />
                      Remove
                    </button>
                  </div>
                </li>
              ))}
            </ul>
          )}
        </div>
      ) : null}

      {addModalOpen ? (
        <Modal
          title="Add Repository"
          onClose={() => {
            if (!addingRepo) setAddModalOpen(false);
          }}
          dismissible={!addingRepo}
          maxWidthClass="max-w-md"
        >
          <form onSubmit={(event) => void handleModalSubmit(event)} className="space-y-4">
            <div>
              <label htmlFor="repo-name-input" className="mb-1 block text-xs font-medium text-slate-300">
                Repository name
              </label>
              <input
                id="repo-name-input"
                type="text"
                aria-label="Repository name"
                required
                value={repoName}
                onChange={(event) => onRepoNameChange(event.target.value)}
                placeholder="Community Index"
                className="w-full rounded-lg border border-[#263049] bg-[#0B0D14] px-3 py-2 text-sm text-white placeholder-slate-500 focus:border-[var(--arr-accent-border)] focus:outline-none"
              />
            </div>

            <div>
              <label htmlFor="repo-url-input" className="mb-1 block text-xs font-medium text-slate-300">
                Index URL
              </label>
              <input
                id="repo-url-input"
                type="url"
                aria-label="Repository index URL"
                required
                value={repoUrl}
                onChange={(event) => onRepoUrlChange(event.target.value)}
                placeholder={repoUrlPlaceholder}
                className="w-full rounded-lg border border-[#263049] bg-[#0B0D14] px-3 py-2 text-sm text-white placeholder-slate-500 focus:border-[var(--arr-accent-border)] focus:outline-none"
              />
            </div>

            {hasEcosystems && ecosystems ? (
              <div>
                <label
                  htmlFor="repo-ecosystem-select"
                  className="mb-1 block text-xs font-medium text-slate-300"
                >
                  Ecosystem
                </label>
                <select
                  id="repo-ecosystem-select"
                  aria-label="Repository ecosystem"
                  value={repoEcosystem}
                  onChange={(event) => onRepoEcosystemChange(event.target.value)}
                  className="w-full rounded-lg border border-[#263049] bg-[#0B0D14] px-3 py-2 text-sm text-white focus:border-[var(--arr-accent-border)] focus:outline-none"
                >
                  {ecosystems.map((ecosystem) => (
                    <option key={ecosystem} value={ecosystem}>
                      {ecosystem}
                    </option>
                  ))}
                </select>
              </div>
            ) : null}

            <div className="flex justify-end gap-2 border-t border-[#1F2638] pt-4">
              <button
                type="button"
                disabled={addingRepo}
                onClick={() => setAddModalOpen(false)}
                className="rounded-lg border border-[#263049] bg-[#141926] px-4 py-2 text-sm font-medium text-slate-200 transition hover:bg-[#1C2336] disabled:opacity-50"
              >
                Cancel
              </button>
              <button
                type="submit"
                disabled={addingRepo}
                className="inline-flex items-center gap-1.5 rounded-lg bg-[var(--arr-accent-btn-bg)] px-4 py-2 text-sm font-semibold text-[var(--arr-accent-btn-fg)] transition hover:bg-[var(--arr-accent-btn-hover)] disabled:opacity-50"
              >
                <Plus className="h-4 w-4" />
                {addingRepo ? 'Adding…' : 'Add Repository'}
              </button>
            </div>
          </form>
        </Modal>
      ) : null}

      {pendingDelete ? (
        <ConfirmDialog
          title="Remove repository?"
          description={
            <>
              Remove <span className="font-semibold text-white">{pendingDelete.name}</span> and
              hide its uninstalled bundles from the catalog?
            </>
          }
          confirmLabel="Remove"
          tone="danger"
          onCancel={() => setPendingDelete(null)}
          onConfirm={() => {
            const target = pendingDelete;
            setPendingDelete(null);
            onDeleteRepo(target);
          }}
        />
      ) : null}
    </section>
  );
}
