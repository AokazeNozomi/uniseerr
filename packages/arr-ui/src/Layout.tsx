import type { ComponentType, ReactNode } from 'react';
import {
  Compass,
  ExternalLink,
  ListChecks,
  LogOut,
  Puzzle,
  Settings,
} from 'lucide-react';
import type { NavTab } from './router';
import type { AccentTheme } from './ui';

export type { NavTab };

export interface LayoutProps {
  appName: string;
  AppIcon: ComponentType<{ className?: string }>;
  activeTab: NavTab;
  onSelectTab: (tab: NavTab) => void;
  username?: string | null;
  authMode?: string | null;
  onLogout: () => void;
  showBrowse?: boolean;
  accent?: AccentTheme;
  queueCount?: number;
  reviewCount?: number;
  children: ReactNode;
}

export function Layout({
  appName,
  AppIcon,
  activeTab,
  onSelectTab,
  username,
  authMode,
  onLogout,
  showBrowse = true,
  accent = 'emerald',
  queueCount,
  reviewCount,
  children,
}: LayoutProps) {
  const showSignOut = authMode !== 'external';
  const navItems: Array<{
    id: NavTab;
    label: string;
    icon: ComponentType<{ className?: string }>;
    badge?: number;
    badgeTone?: 'accent' | 'amber';
  }> = [
    { id: 'library', label: 'Library', icon: AppIcon },
    ...(showBrowse ? [{ id: 'browse' as const, label: 'Browse', icon: Compass }] : []),
    {
      id: 'queue',
      label: 'Queue',
      icon: ListChecks,
      badge: typeof queueCount === 'number' && queueCount > 0 ? queueCount : undefined,
      badgeTone: 'accent',
    },
    {
      id: 'extensions',
      label: 'Extensions',
      icon: Puzzle,
      badge: typeof reviewCount === 'number' && reviewCount > 0 ? reviewCount : undefined,
      badgeTone: 'amber',
    },
    { id: 'settings', label: 'Settings', icon: Settings },
  ];

  return (
    <div data-accent={accent} className="flex min-h-screen bg-[#0B0D14] text-slate-100">
      <aside className="hidden w-56 shrink-0 flex-col border-r border-[#1F2638] bg-[#0E111A] md:flex">
        <div className="flex items-center gap-2.5 border-b border-[#1F2638] px-4 py-3.5">
          <div className="flex h-8 w-8 items-center justify-center rounded-lg bg-[var(--arr-accent-soft)] text-[var(--arr-accent-text)] ring-1 ring-[var(--arr-accent-ring)]">
            <AppIcon className="h-5 w-5" />
          </div>
          <span className="truncate text-sm font-semibold tracking-wide text-white">{appName}</span>
        </div>

        <nav aria-label="Primary navigation" className="flex-1 space-y-1 p-2.5">
          {navItems.map(({ id, label, icon: Icon, badge, badgeTone }) => {
            const active = activeTab === id;
            return (
              <button
                key={id}
                type="button"
                aria-current={active ? 'page' : undefined}
                onClick={() => onSelectTab(id)}
                className={`flex w-full items-center justify-between gap-2 rounded-lg px-3 py-2 text-sm font-medium transition ${
                  active
                    ? 'bg-[var(--arr-accent-soft)] text-[var(--arr-accent-text)] ring-1 ring-[var(--arr-accent-ring)]'
                    : 'text-slate-400 hover:bg-[#171C2B] hover:text-slate-100'
                }`}
              >
                <span className="flex min-w-0 items-center gap-2.5">
                  <Icon className="h-4 w-4 shrink-0" />
                  <span className="truncate">{label}</span>
                </span>
                {badge !== undefined ? (
                  <span
                    className={`rounded-full px-1.5 py-0.5 text-[11px] leading-none font-semibold tabular-nums ${
                      badgeTone === 'amber'
                        ? 'bg-amber-500/20 text-amber-300 ring-1 ring-amber-500/35'
                        : 'bg-[var(--arr-accent-soft)] text-[var(--arr-accent-text)] ring-1 ring-[var(--arr-accent-ring)]'
                    }`}
                  >
                    {badge}
                  </span>
                ) : null}
              </button>
            );
          })}
        </nav>

        <div className="space-y-1.5 border-t border-[#1F2638] p-2.5">
          <a
            href="/api-docs"
            target="_blank"
            rel="noreferrer"
            className="flex items-center justify-between rounded-lg px-3 py-2 text-xs font-medium text-slate-400 transition hover:bg-[#171C2B] hover:text-slate-100"
          >
            <span>API Docs</span>
            <ExternalLink className="h-3.5 w-3.5" />
          </a>
          <div className="flex items-center justify-between rounded-lg bg-[#141926] px-3 py-2">
            <span className="truncate text-xs text-slate-300">{username ?? 'Admin'}</span>
            {showSignOut ? (
              <button
                type="button"
                onClick={onLogout}
                aria-label="Sign out"
                className="rounded p-1 text-slate-400 transition hover:bg-slate-800 hover:text-white"
              >
                <LogOut className="h-3.5 w-3.5" />
              </button>
            ) : null}
          </div>
        </div>
      </aside>

      <div className="flex min-w-0 flex-1 flex-col">
        <header className="flex items-center justify-between border-b border-[#1F2638] bg-[#0E111A] px-4 py-3 md:hidden">
          <div className="flex items-center gap-2">
            <AppIcon className="h-5 w-5 text-[var(--arr-accent-text)]" />
            <span className="font-semibold text-white">{appName}</span>
          </div>
          {showSignOut ? (
            <button
              type="button"
              onClick={onLogout}
              aria-label="Sign out"
              className="rounded-lg border border-[#232B40] px-2.5 py-1.5 text-xs text-slate-300"
            >
              Sign out
            </button>
          ) : null}
        </header>

        <nav
          aria-label="Mobile navigation"
          className="flex gap-1 overflow-x-auto border-b border-[#1F2638] bg-[#0E111A] px-3 py-2 md:hidden"
        >
          {navItems.map(({ id, label, icon: Icon, badge, badgeTone }) => {
            const active = activeTab === id;
            return (
              <button
                key={id}
                type="button"
                aria-current={active ? 'page' : undefined}
                onClick={() => onSelectTab(id)}
                className={`flex shrink-0 items-center gap-1.5 rounded-lg px-3 py-1.5 text-xs font-medium transition ${
                  active
                    ? 'bg-[var(--arr-accent-soft)] text-[var(--arr-accent-text)]'
                    : 'text-slate-400 hover:text-slate-200'
                }`}
              >
                <Icon className="h-3.5 w-3.5" />
                <span>{label}</span>
                {badge !== undefined ? (
                  <span
                    className={`rounded-full px-1.5 py-0.5 text-[10px] leading-none font-semibold tabular-nums ${
                      badgeTone === 'amber'
                        ? 'bg-amber-500/20 text-amber-300'
                        : 'bg-[var(--arr-accent-soft)] text-[var(--arr-accent-text)]'
                    }`}
                  >
                    {badge}
                  </span>
                ) : null}
              </button>
            );
          })}
        </nav>

        <main className="mx-auto w-full max-w-[1600px] flex-1 px-4 py-5 sm:px-6 lg:px-8">
          {children}
        </main>
      </div>
    </div>
  );
}
