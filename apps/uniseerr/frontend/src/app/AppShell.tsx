import { useQueryClient } from '@tanstack/react-query';
import {
  Compass,
  Eye,
  Inbox,
  Library,
  LogOut,
  Menu,
  Settings,
  Sparkles,
  UserCircle2,
  X,
} from 'lucide-react';
import { useState } from 'react';
import { NavLink } from 'react-router-dom';
import { apiFetch } from '../core/api/client';
import { Badge } from '../core/ui/Badge';
import { useToast } from '../core/ui/ToastProvider';
import { useAuth } from './AuthGate';

interface NavEntry {
  to: string;
  label: string;
  icon: typeof Compass;
  adminOnly?: boolean;
}

const NAV_ITEMS: NavEntry[] = [
  { to: '/', label: 'Discover', icon: Compass },
  { to: '/requests', label: 'Requests', icon: Inbox },
  { to: '/library', label: 'Library', icon: Library },
  { to: '/watch-rules', label: 'Watch Rules', icon: Eye },
  { to: '/account', label: 'Account', icon: UserCircle2 },
  { to: '/settings', label: 'Settings', icon: Settings, adminOnly: true },
];

export function AppShell({ children }: { children: React.ReactNode }) {
  const auth = useAuth();
  const queryClient = useQueryClient();
  const { pushToast } = useToast();
  const [sidebarOpen, setSidebarOpen] = useState(false);

  const isAdmin = auth.user?.role === 'admin';
  const visibleItems = NAV_ITEMS.filter((item) => !item.adminOnly || isAdmin);

  async function handleSignOut() {
    try {
      await apiFetch('/api/v1/auth/logout', { method: 'POST' });
      queryClient.clear();
      await queryClient.invalidateQueries({ queryKey: ['auth-status'] });
    } catch (error) {
      pushToast(error instanceof Error ? error.message : 'Sign out failed', 'error');
    }
  }

  return (
    <div className="flex min-h-screen bg-[#0b0f19] text-slate-100">
      {sidebarOpen ? (
        <button
          type="button"
          aria-label="Close navigation menu"
          onClick={() => setSidebarOpen(false)}
          className="fixed inset-0 z-30 bg-black/60 lg:hidden"
        />
      ) : null}

      <aside
        className={`fixed inset-y-0 left-0 z-40 flex w-64 flex-col border-r border-slate-800/80 bg-[#0f1524] transition-transform duration-200 lg:static lg:translate-x-0 ${
          sidebarOpen ? 'translate-x-0' : '-translate-x-full'
        }`}
      >
        <div className="flex h-16 items-center justify-between border-b border-slate-800/70 px-5">
          <div className="flex items-center gap-2.5">
            <div className="flex h-8 w-8 items-center justify-center rounded-xl bg-gradient-to-br from-indigo-500 to-violet-600 text-white">
              <Sparkles className="h-4 w-4" aria-hidden="true" />
            </div>
            <span className="text-lg font-bold tracking-tight text-white">UniSeerr</span>
          </div>
          <button
            type="button"
            onClick={() => setSidebarOpen(false)}
            className="rounded-lg p-1 text-slate-400 hover:bg-slate-800 hover:text-white lg:hidden"
            aria-label="Close sidebar"
          >
            <X className="h-5 w-5" />
          </button>
        </div>

        <nav className="flex-1 space-y-1 p-3" aria-label="Primary">
          {visibleItems.map((entry) => {
            const Icon = entry.icon;
            return (
              <NavLink
                key={entry.to}
                to={entry.to}
                end={entry.to === '/'}
                onClick={() => setSidebarOpen(false)}
                className={({ isActive }) =>
                  `flex items-center gap-3 rounded-xl px-3.5 py-2.5 text-sm font-medium transition ${
                    isActive
                      ? 'bg-indigo-600/20 text-indigo-200 ring-1 ring-indigo-500/30'
                      : 'text-slate-400 hover:bg-slate-800/70 hover:text-slate-100'
                  }`
                }
              >
                <Icon className="h-4 w-4 shrink-0" aria-hidden="true" />
                <span>{entry.label}</span>
              </NavLink>
            );
          })}
        </nav>

        <div className="border-t border-slate-800/70 p-4">
          <div className="mb-3 flex items-center justify-between gap-2">
            <div className="min-w-0">
              <p className="truncate text-sm font-semibold text-slate-100">
                {auth.user?.displayName || auth.user?.username}
              </p>
              <div className="mt-1 flex flex-wrap gap-1">
                <Badge tone={isAdmin ? 'indigo' : 'neutral'}>{isAdmin ? 'Admin' : 'User'}</Badge>
                {auth.effectiveAllowAdult ? <Badge tone="rose">18+ Enabled</Badge> : <Badge tone="emerald">SFW</Badge>}
              </div>
            </div>
          </div>

          {auth.authMode !== 'external' ? (
            <button
              type="button"
              onClick={() => void handleSignOut()}
              className="flex w-full items-center justify-center gap-2 rounded-xl border border-slate-700/70 bg-slate-900/60 px-3 py-2 text-xs font-medium text-slate-300 transition hover:border-slate-600 hover:bg-slate-800 hover:text-white"
            >
              <LogOut className="h-3.5 w-3.5" aria-hidden="true" />
              Sign out
            </button>
          ) : null}
        </div>
      </aside>

      <div className="flex min-w-0 flex-1 flex-col">
        <header className="sticky top-0 z-20 flex h-14 items-center gap-3 border-b border-slate-800/80 bg-[#0b0f19]/90 px-4 backdrop-blur lg:hidden">
          <button
            type="button"
            onClick={() => setSidebarOpen(true)}
            aria-label="Open navigation menu"
            className="rounded-lg p-1.5 text-slate-300 hover:bg-slate-800 hover:text-white"
          >
            <Menu className="h-5 w-5" />
          </button>
          <span className="font-semibold text-white">UniSeerr</span>
        </header>

        <main className="mx-auto w-full max-w-7xl flex-1 px-4 py-6 sm:px-6 lg:px-8">{children}</main>
      </div>
    </div>
  );
}
