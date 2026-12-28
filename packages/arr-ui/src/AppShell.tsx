import { useCallback, useEffect, useState, type ComponentType, type ReactNode } from 'react';
import { ArrAuthView, type ArrAuthStatusLike } from './AuthView';
import { ExternalAuthScreen } from './ExternalAuthScreen';
import { ApiError } from './http';
import { Layout } from './Layout';
import { useAppRoute } from './router';
import { ToastProvider } from './Toast';
import { ErrorBanner, type AccentTheme } from './ui';

export interface ArrShellAuthStatus extends ArrAuthStatusLike {
  authMode?: string | null;
}

export interface ArrAppShellProps<TStatus extends ArrShellAuthStatus> {
  appName: string;
  libraryNoun: string;
  AppIcon: ComponentType<{ className?: string }>;
  accent?: AccentTheme;
  queueCount?: number;
  reviewCount?: number;
  getAuthStatus: () => Promise<TStatus>;
  setup: (credentials: { username: string; password: string }) => Promise<TStatus>;
  login: (credentials: { username: string; password: string }) => Promise<TStatus>;
  logout: () => Promise<void>;
  renderLibrary: () => ReactNode;
  renderBrowse?: (username: string | null | undefined, openExtensions: () => void) => ReactNode;
  renderQueue: (username: string | null | undefined) => ReactNode;
  renderExtensions: () => ReactNode;
  renderSettings: () => ReactNode;
}

export function ArrAppShell<TStatus extends ArrShellAuthStatus>({
  appName,
  libraryNoun,
  AppIcon,
  accent = 'emerald',
  queueCount,
  reviewCount,
  getAuthStatus,
  setup,
  login,
  logout,
  renderLibrary,
  renderBrowse,
  renderQueue,
  renderExtensions,
  renderSettings,
}: ArrAppShellProps<TStatus>) {
  const [authStatus, setAuthStatus] = useState<TStatus | null>(null);
  const [loadingAuth, setLoadingAuth] = useState(true);
  const [authError, setAuthError] = useState<string | null>(null);
  const { activeTab, navigate } = useAppRoute();

  useEffect(() => {
    document.documentElement.dataset.accent = accent;
  }, [accent]);

  const checkAuth = useCallback(async () => {
    setLoadingAuth(true);
    setAuthError(null);
    try {
      const status = await getAuthStatus();
      setAuthStatus(status);
    } catch (caught) {
      setAuthError(caught instanceof ApiError ? caught.message : `Unable to reach ${appName} API.`);
    } finally {
      setLoadingAuth(false);
    }
  }, [appName, getAuthStatus]);

  useEffect(() => {
    void checkAuth();
  }, [checkAuth]);

  const effectiveTab = activeTab === 'browse' && !renderBrowse ? 'library' : activeTab;

  useEffect(() => {
    if (activeTab === 'browse' && !renderBrowse) {
      navigate('library', undefined, { replace: true });
    }
  }, [activeTab, navigate, renderBrowse]);

  async function handleLogout() {
    setAuthError(null);
    try {
      await logout();
      setAuthStatus((current) =>
        current
          ? { ...current, authenticated: false, username: null }
          : ({ initialized: true, authenticated: false } as TStatus),
      );
    } catch (caught) {
      setAuthError(caught instanceof ApiError ? caught.message : 'Unable to sign out.');
    }
  }

  if (loadingAuth) {
    return (
      <div
        data-accent={accent}
        className="flex min-h-screen items-center justify-center bg-[#0B0D14] text-sm text-slate-400"
      >
        Connecting to {appName}…
      </div>
    );
  }

  if (authError && !authStatus) {
    return (
      <div
        data-accent={accent}
        className="flex min-h-screen items-center justify-center bg-[#0B0D14] px-4"
      >
        <div className="w-full max-w-md space-y-4">
          <ErrorBanner message={authError} />
          <button
            type="button"
            onClick={() => void checkAuth()}
            className="w-full rounded-lg bg-[var(--arr-accent-btn-bg)] px-4 py-2 text-sm font-semibold text-[var(--arr-accent-btn-fg)] transition hover:bg-[var(--arr-accent-btn-hover)]"
          >
            Retry
          </button>
        </div>
      </div>
    );
  }

  if (authStatus?.authMode === 'external' && !authStatus.authenticated) {
    return <ExternalAuthScreen appName={appName} accent={accent} onRetry={() => void checkAuth()} />;
  }

  if (!authStatus?.initialized || !authStatus.authenticated) {
    return (
      <ArrAuthView
        appName={appName}
        libraryNoun={libraryNoun}
        AppIcon={AppIcon}
        accent={accent}
        mode={authStatus?.initialized ? 'login' : 'setup'}
        onSubmitSetup={setup}
        onSubmitLogin={login}
        onAuthenticated={(next) => {
          setAuthStatus(next);
          navigate('library');
        }}
        formatError={(caught) => (caught instanceof ApiError ? caught.message : 'Authentication failed.')}
      />
    );
  }

  return (
    <ToastProvider>
      <Layout
        appName={appName}
        AppIcon={AppIcon}
        accent={accent}
        activeTab={effectiveTab}
        onSelectTab={(tab) => navigate(tab)}
        username={authStatus.username}
        authMode={authStatus.authMode}
        onLogout={() => void handleLogout()}
        showBrowse={Boolean(renderBrowse)}
        queueCount={queueCount}
        reviewCount={reviewCount}
      >
        {authError ? (
          <div className="mb-4">
            <ErrorBanner message={authError} />
          </div>
        ) : null}
        {effectiveTab === 'library' ? renderLibrary() : null}
        {effectiveTab === 'browse' && renderBrowse
          ? renderBrowse(authStatus.username, () => navigate('extensions'))
          : null}
        {effectiveTab === 'queue' ? renderQueue(authStatus.username) : null}
        {effectiveTab === 'extensions' ? renderExtensions() : null}
        {effectiveTab === 'settings' ? renderSettings() : null}
      </Layout>
    </ToastProvider>
  );
}
