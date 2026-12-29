import { useQueryClient } from '@tanstack/react-query';
import { useCallback, useEffect, useState, type ComponentType, type ReactNode } from 'react';
import { Outlet, useLocation } from 'react-router-dom';
import { ARR_UNAUTHORIZED_EVENT } from './api';
import { ArrAuthView } from './AuthView';
import { ExternalAuthScreen } from './ExternalAuthScreen';
import { ApiError } from './http';
import { Layout } from './Layout';
import { RouteErrorBoundary } from './primitives/RouteErrorBoundary';
import {
  arrQueryKeys,
  formatActionError,
  resetArrSessionQueries,
  useArrApi,
  useArrAuthStatus,
  useArrShellBadges,
} from './queries';
import { ErrorBanner, type AccentTheme } from './ui';

export interface ArrAppShellProps {
  appName: string;
  libraryNoun: string;
  AppIcon: ComponentType<{ className?: string }>;
  accent?: AccentTheme;
  showBrowse?: boolean;
  children?: ReactNode;
}

export function ArrAppShell({
  appName,
  libraryNoun,
  AppIcon,
  accent = 'emerald',
  showBrowse = true,
  children,
}: ArrAppShellProps) {
  const api = useArrApi();
  const queryClient = useQueryClient();
  const location = useLocation();
  const authQuery = useArrAuthStatus();
  const [logoutError, setLogoutError] = useState<string | null>(null);

  const authStatus = authQuery.data ?? null;
  const isAuthenticated = Boolean(
    !authQuery.isError && authStatus?.initialized && authStatus.authenticated,
  );
  const { queueCount, reviewCount } = useArrShellBadges({ enabled: isAuthenticated });

  useEffect(() => {
    document.documentElement.dataset.accent = accent;
  }, [accent]);

  useEffect(() => {
    const handleUnauthorized = () => {
      void resetArrSessionQueries(queryClient);
    };
    window.addEventListener(ARR_UNAUTHORIZED_EVENT, handleUnauthorized);
    return () => {
      window.removeEventListener(ARR_UNAUTHORIZED_EVENT, handleUnauthorized);
    };
  }, [queryClient]);

  const handleLogout = useCallback(async () => {
    setLogoutError(null);
    try {
      await api.logout();
    } catch (caught) {
      if (!(caught instanceof ApiError && caught.status === 401)) {
        setLogoutError(formatActionError(caught, 'Unable to sign out.'));
        return;
      }
    }
    await resetArrSessionQueries(queryClient);
  }, [api, queryClient]);

  if (authQuery.isPending) {
    return (
      <div
        data-accent={accent}
        className="flex min-h-screen items-center justify-center bg-[#0B0D14] text-sm text-slate-400"
      >
        Connecting to {appName}…
      </div>
    );
  }

  if (authQuery.isError) {
    return (
      <div
        data-accent={accent}
        className="flex min-h-screen items-center justify-center bg-[#0B0D14] px-4"
      >
        <div className="w-full max-w-md space-y-4">
          <ErrorBanner message={formatActionError(authQuery.error, `Unable to reach ${appName} API.`)} />
          <button
            type="button"
            onClick={() => void authQuery.refetch()}
            className="w-full rounded-lg bg-[var(--arr-accent-btn-bg)] px-4 py-2 text-sm font-semibold text-[var(--arr-accent-btn-fg)] transition hover:bg-[var(--arr-accent-btn-hover)]"
          >
            Retry
          </button>
        </div>
      </div>
    );
  }

  if (authStatus?.authMode === 'external' && !authStatus.authenticated) {
    return (
      <ExternalAuthScreen
        appName={appName}
        accent={accent}
        onRetry={() => void authQuery.refetch()}
      />
    );
  }

  if (!authStatus?.initialized || !authStatus.authenticated) {
    return (
      <ArrAuthView
        appName={appName}
        libraryNoun={libraryNoun}
        AppIcon={AppIcon}
        accent={accent}
        mode={authStatus?.initialized ? 'login' : 'setup'}
        onSubmitSetup={api.setup}
        onSubmitLogin={api.login}
        onAuthenticated={(next) => {
          setLogoutError(null);
          queryClient.setQueryData(arrQueryKeys.authStatus, next);
        }}
        formatError={(caught) => formatActionError(caught, 'Authentication failed.')}
      />
    );
  }

  return (
    <Layout
      appName={appName}
      AppIcon={AppIcon}
      accent={accent}
      username={authStatus.username}
      authMode={authStatus.authMode}
      onLogout={() => void handleLogout()}
      showBrowse={showBrowse}
      queueCount={queueCount}
      reviewCount={reviewCount}
    >
      {logoutError ? (
        <div className="mb-4">
          <ErrorBanner message={logoutError} />
        </div>
      ) : null}
      <RouteErrorBoundary resetKey={location.pathname} title={`Failed to render ${appName} view`}>
        {children ?? <Outlet />}
      </RouteErrorBoundary>
    </Layout>
  );
}
