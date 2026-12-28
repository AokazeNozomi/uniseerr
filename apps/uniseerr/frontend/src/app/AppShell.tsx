import { useQuery } from '@tanstack/react-query';
import {
  Compass,
  Eye,
  Inbox,
  Library,
  LogOut,
  Menu,
  Puzzle,
  Search,
  Settings,
  Sparkles,
  UserCircle2,
  X,
} from 'lucide-react';
import { useEffect, useMemo, useRef, useState } from 'react';
import { NavLink, useLocation, useNavigate, useSearchParams } from 'react-router-dom';
import { apiFetch, ApiError } from '../core/api/client';
import { getDiscoverProviders } from '../core/api/extensions';
import { TERMINAL_REQUEST_STATUSES, type MediaRequest } from '../core/api/types';
import { useDebouncedValue } from '../core/hooks/useDebouncedValue';
import { Badge } from '../core/ui/Badge';
import { SearchableSelect, type SearchableSelectOption } from '../core/ui/SearchableSelect';
import { useToast } from '../core/ui/ToastProvider';
import { useAuth, useSessionReset } from './AuthGate';

interface NavEntry {
  to: string;
  label: string;
  icon: typeof Compass;
  adminOnly?: boolean;
  showPendingCount?: boolean;
}

const PRIMARY_NAV_ITEMS: NavEntry[] = [
  { to: '/', label: 'Discover', icon: Compass },
  { to: '/requests', label: 'Requests', icon: Inbox, showPendingCount: true },
  { to: '/library', label: 'Library', icon: Library },
  { to: '/watch-rules', label: 'Watch Rules', icon: Eye },
  { to: '/extensions', label: 'Extensions', icon: Puzzle, adminOnly: true },
  { to: '/settings', label: 'Settings', icon: Settings, adminOnly: true },
];

export function AppShell({ children }: { children: React.ReactNode }) {
  const auth = useAuth();
  const resetSession = useSessionReset();
  const { pushToast } = useToast();
  const location = useLocation();
  const navigate = useNavigate();
  const [searchParams] = useSearchParams();
  const [sidebarOpen, setSidebarOpen] = useState(false);

  const isAdmin = auth.user?.role === 'admin';
  const visibleItems = PRIMARY_NAV_ITEMS.filter((item) => !item.adminOnly || isAdmin);

  const mobileTabItems: NavEntry[] = [
    PRIMARY_NAV_ITEMS[0]!,
    PRIMARY_NAV_ITEMS[1]!,
    PRIMARY_NAV_ITEMS[2]!,
    PRIMARY_NAV_ITEMS[3]!,
    isAdmin
      ? { to: '/extensions', label: 'Extensions', icon: Puzzle }
      : { to: '/account', label: 'Account', icon: UserCircle2 },
  ];

  const requestsQuery = useQuery({
    queryKey: ['requests'],
    queryFn: ({ signal }) => apiFetch<{ items?: MediaRequest[] }>('/api/v1/requests', { signal }),
    retry: false,
  });

  const providersQuery = useQuery({
    queryKey: ['discover-providers'],
    queryFn: ({ signal }) => getDiscoverProviders(signal),
    retry: false,
  });

  const activeRequestCount = useMemo(() => {
    const items = requestsQuery.data?.items;
    if (!Array.isArray(items)) {
      return 0;
    }
    return items.filter((entry) => !TERMINAL_REQUEST_STATUSES.has(entry.status)).length;
  }, [requestsQuery.data]);

  const providerOptions = useMemo<SearchableSelectOption[]>(() => {
    const items = providersQuery.data?.items;
    const options: SearchableSelectOption[] = [{ value: '', label: 'All Sources' }];
    if (!Array.isArray(items)) {
      return options;
    }
    for (const provider of items) {
      options.push({
        value: provider.id,
        label: provider.name,
        description: provider.media.length > 0 ? provider.media.join(', ') : undefined,
        group: provider.isBuiltin ? 'Built-in' : 'Extensions',
      });
    }
    return options;
  }, [providersQuery.data]);

  const urlQuery = location.pathname === '/' ? searchParams.get('q') ?? '' : '';
  const urlProvider = location.pathname === '/' ? searchParams.get('provider') ?? '' : '';

  const [searchInput, setSearchInput] = useState(urlQuery);
  const editedPathnameRef = useRef<string | null>(null);
  const debouncedSearch = useDebouncedValue(searchInput, 150);

  useEffect(() => {
    if (editedPathnameRef.current !== null && editedPathnameRef.current !== location.pathname) {
      editedPathnameRef.current = null;
    }
    if (location.pathname === '/' && editedPathnameRef.current !== location.pathname) {
      setSearchInput(urlQuery);
    }
  }, [location.pathname, urlQuery]);

  useEffect(() => {
    if (editedPathnameRef.current === null || debouncedSearch !== searchInput) {
      return;
    }
    if (editedPathnameRef.current !== location.pathname) {
      editedPathnameRef.current = null;
      return;
    }
    const nextTrimmed = debouncedSearch.trim();
    const currentTrimmed = urlQuery.trim();
    if (location.pathname === '/' && nextTrimmed === currentTrimmed) {
      editedPathnameRef.current = null;
      return;
    }
    const nextParams = location.pathname === '/' ? new URLSearchParams(searchParams) : new URLSearchParams();
    nextParams.delete('page');
    if (nextTrimmed) {
      nextParams.set('q', nextTrimmed);
      nextParams.delete('rail');
      nextParams.delete('railTitle');
    } else {
      nextParams.delete('q');
    }
    editedPathnameRef.current = null;
    const suffix = nextParams.toString();
    navigate(suffix ? `/?${suffix}` : '/', { replace: location.pathname === '/' });
  }, [debouncedSearch, location.pathname, navigate, searchInput, searchParams, urlQuery]);

  function handleProviderChange(nextProvider: string) {
    editedPathnameRef.current = null;
    const nextParams = location.pathname === '/' ? new URLSearchParams(searchParams) : new URLSearchParams();
    nextParams.delete('page');
    nextParams.delete('rail');
    nextParams.delete('railTitle');
    if (nextProvider) {
      nextParams.set('provider', nextProvider);
    } else {
      nextParams.delete('provider');
    }
    const trimmed = searchInput.trim();
    if (trimmed) {
      nextParams.set('q', trimmed);
    } else {
      nextParams.delete('q');
    }
    const suffix = nextParams.toString();
    navigate(suffix ? `/?${suffix}` : '/');
  }

  function handleSearchSubmit(event: React.FormEvent) {
    event.preventDefault();
    editedPathnameRef.current = null;
    const nextParams = location.pathname === '/' ? new URLSearchParams(searchParams) : new URLSearchParams();
    nextParams.delete('page');
    nextParams.delete('rail');
    nextParams.delete('railTitle');
    const trimmed = searchInput.trim();
    if (trimmed) {
      nextParams.set('q', trimmed);
    } else {
      nextParams.delete('q');
    }
    const suffix = nextParams.toString();
    navigate(suffix ? `/?${suffix}` : '/');
  }

  async function handleSignOut() {
    try {
      await apiFetch('/api/v1/auth/logout', { method: 'POST' });
    } catch (error) {
      if (!(error instanceof ApiError && error.status === 401)) {
        pushToast(error instanceof Error ? error.message : 'Sign out failed', 'error');
        return;
      }
    }
    await resetSession();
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
        className={`fixed inset-y-0 left-0 z-40 flex w-64 flex-col border-r border-slate-800/80 bg-[#0f1524] transition-transform duration-200 lg:sticky lg:top-0 lg:h-screen lg:translate-x-0 ${
          sidebarOpen ? 'translate-x-0' : '-translate-x-full'
        }`}
      >
        <div className="flex h-16 shrink-0 items-center justify-between border-b border-slate-800/70 px-5">
          <NavLink
            to="/"
            onClick={() => setSidebarOpen(false)}
            className="flex items-center gap-2.5 focus:outline-none focus-visible:ring-2 focus-visible:ring-sky-400 rounded-lg"
          >
            <div className="flex h-8 w-8 items-center justify-center rounded-xl bg-gradient-to-br from-sky-500 to-sky-600 text-white shadow-md shadow-sky-950/60">
              <Sparkles className="h-4 w-4" aria-hidden="true" />
            </div>
            <span className="text-lg font-bold tracking-tight text-white">UniSeerr</span>
          </NavLink>
          <button
            type="button"
            onClick={() => setSidebarOpen(false)}
            className="rounded-lg p-1 text-slate-400 hover:bg-slate-800 hover:text-white lg:hidden"
            aria-label="Close sidebar"
          >
            <X className="h-5 w-5" />
          </button>
        </div>

        <nav className="scrollbar-thin flex-1 space-y-1 overflow-y-auto p-3" aria-label="Primary">
          {visibleItems.map((entry) => {
            const Icon = entry.icon;
            return (
              <NavLink
                key={entry.to}
                to={entry.to}
                end={entry.to === '/'}
                onClick={() => setSidebarOpen(false)}
                className={({ isActive }) =>
                  `flex items-center justify-between gap-2 rounded-xl px-3.5 py-2.5 text-sm font-medium transition ${
                    isActive
                      ? 'bg-sky-500/15 text-sky-200 ring-1 ring-sky-400/35'
                      : 'text-slate-400 hover:bg-slate-800/70 hover:text-slate-100'
                  }`
                }
              >
                <span className="flex min-w-0 items-center gap-3">
                  <Icon className="h-4 w-4 shrink-0" aria-hidden="true" />
                  <span className="truncate">{entry.label}</span>
                </span>
                {entry.showPendingCount && activeRequestCount > 0 ? (
                  <span
                    aria-label={`${activeRequestCount} active requests`}
                    className="rounded-full bg-sky-500/20 px-2 py-0.5 text-[11px] font-semibold text-sky-200 ring-1 ring-sky-400/30"
                  >
                    {activeRequestCount}
                  </span>
                ) : null}
              </NavLink>
            );
          })}
        </nav>

        <div className="shrink-0 space-y-3 border-t border-slate-800/70 p-4">
          <NavLink
            to="/account"
            onClick={() => setSidebarOpen(false)}
            className={({ isActive }) =>
              `block rounded-xl border p-3 transition ${
                isActive
                  ? 'border-sky-400/40 bg-sky-500/10'
                  : 'border-slate-800 bg-slate-900/50 hover:border-slate-700 hover:bg-slate-800/60'
              }`
            }
          >
            <div className="flex items-center gap-2.5">
              <UserCircle2 className="h-8 w-8 shrink-0 text-slate-400" aria-hidden="true" />
              <div className="min-w-0">
                <p className="truncate text-sm font-semibold text-slate-100">
                  {auth.user?.displayName || auth.user?.username}
                </p>
                <div className="mt-1 flex flex-wrap gap-1">
                  <Badge tone={isAdmin ? 'sky' : 'neutral'}>{isAdmin ? 'Admin' : 'User'}</Badge>
                  {auth.effectiveAllowAdult ? (
                    <Badge tone="rose">18+</Badge>
                  ) : (
                    <Badge tone="emerald">SFW</Badge>
                  )}
                </div>
              </div>
            </div>
          </NavLink>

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
        <header className="sticky top-0 z-20 flex h-16 items-center gap-3 border-b border-slate-800/80 bg-[#0b0f19]/90 px-4 backdrop-blur sm:px-6 lg:px-8">
          <button
            type="button"
            onClick={() => setSidebarOpen(true)}
            aria-label="Open navigation menu"
            className="rounded-lg p-1.5 text-slate-300 hover:bg-slate-800 hover:text-white lg:hidden"
          >
            <Menu className="h-5 w-5" />
          </button>

          <form
            onSubmit={handleSearchSubmit}
            className="flex min-w-0 flex-1 items-center gap-2.5"
            role="search"
          >
            <div className="relative min-w-0 flex-1 max-w-xl">
              <Search
                className="pointer-events-none absolute top-1/2 left-3.5 h-4 w-4 -translate-y-1/2 text-slate-400"
                aria-hidden="true"
              />
              <input
                type="search"
                value={searchInput}
                onChange={(event) => {
                  editedPathnameRef.current = location.pathname;
                  setSearchInput(event.target.value);
                }}
                placeholder="Search titles…"
                aria-label="Search titles"
                className="w-full rounded-xl border border-slate-700/80 bg-[#141c2f] py-2 pr-9 pl-10 text-sm text-white placeholder-slate-400 transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
              />
              {searchInput ? (
                <button
                  type="button"
                  onClick={() => {
                    editedPathnameRef.current = location.pathname;
                    setSearchInput('');
                  }}
                  aria-label="Clear global search"
                  className="absolute top-1/2 right-2.5 -translate-y-1/2 rounded-md p-1 text-slate-400 hover:text-white"
                >
                  <X className="h-3.5 w-3.5" aria-hidden="true" />
                </button>
              ) : null}
            </div>

            <div className="hidden w-48 shrink-0 sm:block">
              <SearchableSelect
                options={providerOptions}
                value={urlProvider}
                onChange={handleProviderChange}
                placeholder="All Sources"
                searchPlaceholder="Filter sources…"
                emptyMessage="No sources found."
                ariaLabel="Source filter"
                compact
                dropdownAlign="right"
                clearable={Boolean(urlProvider)}
                clearLabel="Clear source filter"
              />
            </div>
          </form>
        </header>

        <main className="mx-auto w-full max-w-7xl flex-1 px-4 py-6 pb-24 sm:px-6 lg:px-8 lg:pb-8">
          {children}
        </main>

        <nav
          aria-label="Mobile navigation"
          className="fixed right-0 bottom-0 left-0 z-20 flex items-stretch justify-around border-t border-slate-800/90 bg-[#0f1524]/95 px-1 pt-1.5 pb-[max(0.375rem,env(safe-area-inset-bottom))] backdrop-blur lg:hidden"
        >
          {mobileTabItems.map((entry) => {
            const Icon = entry.icon;
            return (
              <NavLink
                key={entry.to}
                to={entry.to}
                end={entry.to === '/'}
                className={({ isActive }) =>
                  `relative flex min-w-0 flex-1 flex-col items-center gap-0.5 rounded-lg px-1 py-1 text-[10px] font-medium transition ${
                    isActive ? 'text-sky-300' : 'text-slate-400 hover:text-slate-100'
                  }`
                }
              >
                <span className="relative">
                  <Icon className="h-5 w-5" aria-hidden="true" />
                  {entry.showPendingCount && activeRequestCount > 0 ? (
                    <span className="absolute -top-1 -right-2 min-w-[16px] rounded-full bg-sky-500 px-1 text-center text-[9px] leading-4 font-bold text-white">
                      {activeRequestCount > 99 ? '99+' : activeRequestCount}
                    </span>
                  ) : null}
                </span>
                <span className="truncate">{entry.label}</span>
              </NavLink>
            );
          })}
        </nav>
      </div>
    </div>
  );
}
