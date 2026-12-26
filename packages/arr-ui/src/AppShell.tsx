import { useCallback, useEffect, useState, type ComponentType, type ReactNode } from 'react';
import { ArrAuthView, type ArrAuthStatusLike } from './AuthView';
import { ExternalAuthScreen } from './ExternalAuthScreen';
import { ApiError } from './http';
import { Layout, type NavTab } from './Layout';
import { ErrorBanner } from './ui';

export interface ArrShellAuthStatus extends ArrAuthStatusLike {
  authMode?: string | null;
}

export function ArrAppShell<TStatus extends ArrShellAuthStatus>({
  appName,
  libraryNoun,
  AppIcon,
  getAuthStatus,
  setup,
  login,
  logout,
  renderLibrary,
  renderQueue,
  renderExtensions,
  renderSettings,
}: {
  appName: string;
  libraryNoun: string;
  AppIcon: ComponentType<{ className?: string }>;
  getAuthStatus: () => Promise<TStatus>;
  setup: (credentials: { username: string; password: string }) => Promise<TStatus>;
  login: (credentials: { username: string; password: string }) => Promise<TStatus>;
  logout: () => Promise<void>;
  renderLibrary: () => ReactNode;
  renderQueue: (username: string | null | undefined) => ReactNode;
  renderExtensions: () => ReactNode;
  renderSettings: () => ReactNode;
}) {
  const [authStatus, setAuthStatus] = useState<TStatus | null>(null);
  const [loadingAuth, setLoadingAuth] = useState(true);
  const [authError, setAuthError] = useState<string | null>(null);
  const [activeTab, setActiveTab] = useState<NavTab>('library');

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
      <div className="flex min-h-screen items-center justify-center bg-[#0B0D14] text-sm text-slate-400">
        Connecting to {appName}…
      </div>
    );
  }

  if (authError && !authStatus) {
    return (
      <div className="flex min-h-screen items-center justify-center bg-[#0B0D14] px-4">
        <div className="w-full max-w-md space-y-4">
          <ErrorBanner message={authError} />
          <button
            type="button"
            onClick={() => void checkAuth()}
            className="w-full rounded-lg bg-indigo-600 px-4 py-2 text-sm font-semibold text-white hover:bg-indigo-500"
          >
            Retry
          </button>
        </div>
      </div>
    );
  }

  if (authStatus?.authMode === 'external' && !authStatus.authenticated) {
    return <ExternalAuthScreen appName={appName} onRetry={() => void checkAuth()} />;
  }

  if (!authStatus?.initialized) {
    return (
      <ArrAuthView
        appName={appName}
        libraryNoun={libraryNoun}
        AppIcon={AppIcon}
        mode="setup"
        onSubmitSetup={setup}
        onSubmitLogin={login}
        onAuthenticated={(next) => {
          setAuthStatus(next);
          setActiveTab('library');
        }}
        formatError={(caught) => (caught instanceof ApiError ? caught.message : 'Authentication failed.')}
      />
    );
  }

  if (!authStatus.authenticated) {
    return (
      <ArrAuthView
        appName={appName}
        libraryNoun={libraryNoun}
        AppIcon={AppIcon}
        mode="login"
        onSubmitSetup={setup}
        onSubmitLogin={login}
        onAuthenticated={(next) => {
          setAuthStatus(next);
          setActiveTab('library');
        }}
        formatError={(caught) => (caught instanceof ApiError ? caught.message : 'Authentication failed.')}
      />
    );
  }

  return (
    <Layout
      appName={appName}
      AppIcon={AppIcon}
      activeTab={activeTab}
      onSelectTab={setActiveTab}
      username={authStatus.username}
      authMode={authStatus.authMode}
      onLogout={() => void handleLogout()}
    >
      {authError ? (
        <div className="mb-4">
          <ErrorBanner message={authError} />
        </div>
      ) : null}
      {activeTab === 'library' ? renderLibrary() : null}
      {activeTab === 'queue' ? renderQueue(authStatus.username) : null}
      {activeTab === 'extensions' ? renderExtensions() : null}
      {activeTab === 'settings' ? renderSettings() : null}
    </Layout>
  );
}
