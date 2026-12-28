import { useCallback, useEffect, useState } from 'react';

export type NavTab = 'library' | 'browse' | 'queue' | 'extensions' | 'settings';

export const VALID_NAV_TABS: readonly NavTab[] = [
  'library',
  'browse',
  'queue',
  'extensions',
  'settings',
] as const;

const VALID_TAB_SET = new Set<string>(VALID_NAV_TABS);

export interface ParsedAppLocation {
  tab: NavTab;
  params: URLSearchParams;
  isCanonical: boolean;
}

export function parseAppLocation(pathname: string, search = ''): ParsedAppLocation {
  const normalizedPath = pathname.replace(/\/+$/, '') || '/';
  const match = /^\/([^/]+)$/.exec(normalizedPath);
  const segment = match ? match[1].toLowerCase() : '';
  const isKnownTab = VALID_TAB_SET.has(segment);
  const tab: NavTab = isKnownTab ? (segment as NavTab) : 'library';
  const params = new URLSearchParams(search);
  return {
    tab,
    params,
    isCanonical: isKnownTab && normalizedPath === `/${tab}`,
  };
}

export function buildAppUrl(
  tab: NavTab,
  params?: Record<string, string | null | undefined> | URLSearchParams,
): string {
  const searchParams =
    params instanceof URLSearchParams ? new URLSearchParams(params) : new URLSearchParams();
  if (params && !(params instanceof URLSearchParams)) {
    for (const [key, value] of Object.entries(params)) {
      if (value !== null && value !== undefined && value !== '') {
        searchParams.set(key, value);
      }
    }
  }
  const query = searchParams.toString();
  return query ? `/${tab}?${query}` : `/${tab}`;
}

interface RouteSnapshot {
  pathname: string;
  search: string;
}

const routeListeners = new Set<() => void>();

function notifyRouteListeners() {
  for (const listener of routeListeners) {
    listener();
  }
}

function readWindowSnapshot(): RouteSnapshot {
  if (typeof window === 'undefined') {
    return { pathname: '/library', search: '' };
  }
  return { pathname: window.location.pathname, search: window.location.search };
}

export interface AppRouteState {
  activeTab: NavTab;
  searchParams: URLSearchParams;
  navigate: (
    tab: NavTab,
    params?: Record<string, string | null | undefined> | URLSearchParams,
    options?: { replace?: boolean },
  ) => void;
  updateParams: (
    updates: Record<string, string | null | undefined>,
    options?: { replace?: boolean },
  ) => void;
}

export function useAppRoute(): AppRouteState {
  const [snapshot, setSnapshot] = useState<RouteSnapshot>(readWindowSnapshot);

  useEffect(() => {
    const sync = () => setSnapshot(readWindowSnapshot());
    routeListeners.add(sync);
    window.addEventListener('popstate', sync);
    return () => {
      routeListeners.delete(sync);
      window.removeEventListener('popstate', sync);
    };
  }, []);

  const parsed = parseAppLocation(snapshot.pathname, snapshot.search);

  useEffect(() => {
    if (typeof window === 'undefined') return;
    if (!parsed.isCanonical) {
      const normalizedPath = snapshot.pathname.replace(/\/+$/, '') || '/';
      const keepSearch = normalizedPath === '/' ? snapshot.search : '';
      const targetUrl = `/${parsed.tab}${keepSearch}`;
      window.history.replaceState(null, '', targetUrl);
      setSnapshot({ pathname: `/${parsed.tab}`, search: keepSearch });
      notifyRouteListeners();
    }
  }, [parsed.isCanonical, parsed.tab, snapshot.pathname, snapshot.search]);

  const navigate = useCallback(
    (
      tab: NavTab,
      params?: Record<string, string | null | undefined> | URLSearchParams,
      options?: { replace?: boolean },
    ) => {
      if (typeof window === 'undefined') return;
      const targetUrl = buildAppUrl(tab, params);
      const currentUrl = `${window.location.pathname}${window.location.search}`;
      if (targetUrl === currentUrl) return;
      if (options?.replace) {
        window.history.replaceState(null, '', targetUrl);
      } else {
        window.history.pushState(null, '', targetUrl);
      }
      notifyRouteListeners();
    },
    [],
  );

  const updateParams = useCallback(
    (
      updates: Record<string, string | null | undefined>,
      options?: { replace?: boolean },
    ) => {
      if (typeof window === 'undefined') return;
      const current = parseAppLocation(window.location.pathname, window.location.search);
      const nextParams = new URLSearchParams(current.params);
      for (const [key, value] of Object.entries(updates)) {
        if (value === null || value === undefined || value === '') {
          nextParams.delete(key);
        } else {
          nextParams.set(key, value);
        }
      }
      const query = nextParams.toString();
      const targetPath = current.isCanonical ? `/${current.tab}` : window.location.pathname;
      const targetUrl = query ? `${targetPath}?${query}` : targetPath;
      const currentUrl = `${window.location.pathname}${window.location.search}`;
      if (targetUrl === currentUrl) return;
      if (options?.replace !== false) {
        window.history.replaceState(null, '', targetUrl);
      } else {
        window.history.pushState(null, '', targetUrl);
      }
      notifyRouteListeners();
    },
    [],
  );

  return {
    activeTab: parsed.tab,
    searchParams: parsed.params,
    navigate,
    updateParams,
  };
}
