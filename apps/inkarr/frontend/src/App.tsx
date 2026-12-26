import { useCallback, useEffect, useState } from 'react';
import { BookOpen } from 'lucide-react';
import { ErrorBanner, ExternalAuthScreen, Layout, type NavTab } from '@uniseerr/arr-ui';
import { api, ApiError } from './api/client';
import type { AuthStatus } from './api/types';
import { AuthView } from './views/AuthView';
import { ExtensionsView } from './views/ExtensionsView';
import { LibraryView } from './views/LibraryView';
import { QueueView } from './views/QueueView';
import { SettingsView } from './views/SettingsView';

export function App() {
  const [authStatus, setAuthStatus] = useState<AuthStatus | null>(null);
  const [loadingAuth, setLoadingAuth] = useState(true);
  const [authError, setAuthError] = useState<string | null>(null);
  const [activeTab, setActiveTab] = useState<NavTab>('library');

  const checkAuth = useCallback(async () => {
    setLoadingAuth(true);
    setAuthError(null);
    try {
      const status = await api.getAuthStatus();
      setAuthStatus(status);
    } catch (caught) {
      setAuthError(caught instanceof ApiError ? caught.message : 'Unable to reach Inkarr API.');
    } finally {
      setLoadingAuth(false);
    }
  }, []);

  useEffect(() => {
    void checkAuth();
  }, [checkAuth]);

  async function handleLogout() {
    setAuthError(null);
    try {
      await api.logout();
      setAuthStatus((current) =>
        current
          ? { ...current, authenticated: false, username: null }
          : { initialized: true, authenticated: false },
      );
    } catch (caught) {
      setAuthError(caught instanceof ApiError ? caught.message : 'Unable to sign out.');
    }
  }

  if (loadingAuth) {
    return (
      <div className="flex min-h-screen items-center justify-center bg-[#0B0D14] text-sm text-slate-400">
        Connecting to Inkarr…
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
    return <ExternalAuthScreen appName="Inkarr" onRetry={() => void checkAuth()} />;
  }

  if (!authStatus?.initialized) {
    return (
      <AuthView
        mode="setup"
        onAuthenticated={(next) => {
          setAuthStatus(next);
          setActiveTab('library');
        }}
      />
    );
  }

  if (!authStatus.authenticated) {
    return (
      <AuthView
        mode="login"
        onAuthenticated={(next) => {
          setAuthStatus(next);
          setActiveTab('library');
        }}
      />
    );
  }

  return (
    <Layout
      appName="Inkarr"
      AppIcon={BookOpen}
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
      {activeTab === 'library' ? <LibraryView /> : null}
      {activeTab === 'queue' ? <QueueView username={authStatus.username} /> : null}
      {activeTab === 'extensions' ? <ExtensionsView /> : null}
      {activeTab === 'settings' ? <SettingsView /> : null}
    </Layout>
  );
}
