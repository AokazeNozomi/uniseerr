import type { FormEvent } from 'react';
import { Plus, RefreshCw, Trash2 } from 'lucide-react';
import type { ArrExtensionRepo } from './api';
import { Badge } from './ui';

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
  onAddRepo: (event: FormEvent<HTMLFormElement>) => void;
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
  return (
    <section className="rounded-xl border border-[#1F2638] bg-[#111520] p-5">
      <h2 className="text-base font-semibold text-white">Extension Repositories</h2>
      <form
        onSubmit={onAddRepo}
        className={`mt-4 grid grid-cols-1 gap-3 ${
          hasEcosystems ? 'sm:grid-cols-[1fr_2fr_auto_auto]' : 'sm:grid-cols-[1fr_2fr_auto]'
        }`}
      >
        <input
          type="text"
          aria-label="Repository name"
          required
          value={repoName}
          onChange={(event) => onRepoNameChange(event.target.value)}
          placeholder="Repository name"
          className="rounded-lg border border-[#263049] bg-[#0B0D14] px-3 py-2 text-sm text-white placeholder-slate-500 focus:border-indigo-500 focus:outline-none"
        />
        <input
          type="url"
          aria-label="Repository index URL"
          required
          value={repoUrl}
          onChange={(event) => onRepoUrlChange(event.target.value)}
          placeholder={repoUrlPlaceholder}
          className="rounded-lg border border-[#263049] bg-[#0B0D14] px-3 py-2 text-sm text-white placeholder-slate-500 focus:border-indigo-500 focus:outline-none"
        />
        {hasEcosystems && ecosystems ? (
          <select
            aria-label="Repository ecosystem"
            value={repoEcosystem}
            onChange={(event) => onRepoEcosystemChange(event.target.value)}
            className="rounded-lg border border-[#263049] bg-[#0B0D14] px-3 py-2 text-sm text-white focus:border-indigo-500 focus:outline-none"
          >
            {ecosystems.map((ecosystem) => (
              <option key={ecosystem} value={ecosystem}>
                {ecosystem}
              </option>
            ))}
          </select>
        ) : null}
        <button
          type="submit"
          disabled={addingRepo}
          className="inline-flex items-center justify-center gap-1.5 rounded-lg bg-indigo-600 px-4 py-2 text-sm font-semibold text-white transition hover:bg-indigo-500 disabled:opacity-50"
        >
          <Plus className="h-4 w-4" />
          Add Repo
        </button>
      </form>

      {repos.length === 0 ? (
        <p className="mt-5 text-center text-xs text-slate-500">
          No extension repositories configured.
        </p>
      ) : (
        <ul className="mt-4 divide-y divide-[#1F2638]">
          {repos.map((repo) => (
            <li key={repo.id} className="flex items-center justify-between gap-4 py-3">
              <div className="min-w-0">
                <div className="flex flex-wrap items-center gap-2">
                  <p className="truncate text-sm font-medium text-white">{repo.name}</p>
                  {hasEcosystems && repo.ecosystem ? (
                    <Badge tone="indigo">{repo.ecosystem}</Badge>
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
                  className="inline-flex items-center gap-1 rounded-lg border border-[#263049] px-2.5 py-1.5 text-xs text-slate-300 transition hover:border-indigo-500/40 hover:bg-indigo-500/10 hover:text-indigo-200 disabled:opacity-50"
                >
                  <RefreshCw className="h-3.5 w-3.5" />
                  Sync
                </button>
                <button
                  type="button"
                  disabled={isBusy(repo.id)}
                  onClick={() => onDeleteRepo(repo)}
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
    </section>
  );
}
