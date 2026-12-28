import { useCallback, useEffect, useState } from 'react';
import { BookOpen } from 'lucide-react';
import { ArrAppShell, ArrBrowseView, type ArrCatalogItem } from '@uniseerr/arr-ui';
import { api } from './api/client';
import type { CredentialsInput, LibraryWork } from './api/types';
import { countActionableReviews, ExtensionsView } from './views/ExtensionsView';
import { LibraryView } from './views/LibraryView';
import { buildQueueSummary, QueueView, type QueueSummary } from './views/QueueView';
import { SettingsView } from './views/SettingsView';

function buildLibraryKeys(works: readonly LibraryWork[]): ReadonlySet<string> {
  const keys = new Set<string>();
  for (const work of works) {
    keys.add(`${work.providerId}:${work.id}`);
    for (const [provider, externalId] of Object.entries(work.canonicalIds)) {
      if (provider.trim() && externalId.trim()) {
        keys.add(`${provider}:${externalId}`);
      }
    }
  }
  return keys;
}

export function App() {
  const [authenticated, setAuthenticated] = useState(false);
  const [libraryKeys, setLibraryKeys] = useState<ReadonlySet<string>>(() => new Set());
  const [queuedKeys, setQueuedKeys] = useState<ReadonlySet<string>>(() => new Set());
  const [queueCount, setQueueCount] = useState(0);
  const [reviewCount, setReviewCount] = useState(0);

  const resetSummary = useCallback(() => {
    setLibraryKeys(new Set());
    setQueuedKeys(new Set());
    setQueueCount(0);
    setReviewCount(0);
  }, []);

  const getAuthStatus = useCallback(async () => {
    const status = await api.getAuthStatus();
    setAuthenticated(Boolean(status.authenticated));
    if (!status.authenticated) {
      resetSummary();
    }
    return status;
  }, [resetSummary]);

  const setup = useCallback(async (credentials: CredentialsInput) => {
    const status = await api.setup(credentials);
    setAuthenticated(Boolean(status.authenticated));
    return status;
  }, []);

  const login = useCallback(async (credentials: CredentialsInput) => {
    const status = await api.login(credentials);
    setAuthenticated(Boolean(status.authenticated));
    return status;
  }, []);

  const logout = useCallback(async () => {
    await api.logout();
    setAuthenticated(false);
    resetSummary();
  }, [resetSummary]);

  useEffect(() => {
    if (!authenticated) return;
    let cancelled = false;

    void Promise.allSettled([
      api.getLibrary(),
      api.getQueue(),
      api.getRequests(),
      api.getExtensions(),
    ]).then(([libraryResult, queueResult, requestsResult, extensionsResult]) => {
      if (cancelled) return;
      if (libraryResult.status === 'fulfilled') {
        setLibraryKeys(buildLibraryKeys(libraryResult.value));
      }
      if (queueResult.status === 'fulfilled' && requestsResult.status === 'fulfilled') {
        const summary = buildQueueSummary(queueResult.value, requestsResult.value);
        setQueueCount(summary.queueCount);
        setQueuedKeys((current) => {
          const next = new Set(summary.queuedKeys);
          for (const key of current) next.add(key);
          return next;
        });
      }
      if (extensionsResult.status === 'fulfilled') {
        setReviewCount(countActionableReviews(extensionsResult.value));
      }
    });

    return () => {
      cancelled = true;
    };
  }, [authenticated]);

  const handleWorksChange = useCallback((works: readonly LibraryWork[]) => {
    setLibraryKeys(buildLibraryKeys(works));
  }, []);

  const handleQueueSummaryChange = useCallback((summary: QueueSummary) => {
    setQueueCount(summary.queueCount);
    setQueuedKeys((current) => {
      const next = new Set(summary.queuedKeys);
      for (const key of current) {
        const separatorIndex = key.indexOf(':');
        const externalId = separatorIndex >= 0 ? key.slice(separatorIndex + 1) : key;
        if (
          summary.activeWorkCodes.has(key) ||
          summary.unprefixedActiveWorkCodes.has(externalId)
        ) {
          next.add(key);
        }
      }
      return next;
    });
  }, []);

  const handleQueued = useCallback((item: ArrCatalogItem) => {
    const key = `${item.providerId}:${item.externalId}`;
    setQueuedKeys((current) => {
      if (current.has(key)) return current;
      const next = new Set(current);
      next.add(key);
      return next;
    });
    setQueueCount((current) => current + 1);
  }, []);

  return (
    <ArrAppShell
      appName="Inkarr"
      libraryNoun="manga"
      AppIcon={BookOpen}
      accent="emerald"
      queueCount={queueCount}
      reviewCount={reviewCount}
      getAuthStatus={getAuthStatus}
      setup={setup}
      login={login}
      logout={logout}
      renderLibrary={() => <LibraryView onWorksChange={handleWorksChange} />}
      renderBrowse={(username, openExtensions) => (
        <ArrBrowseView
          appName="Inkarr"
          username={username}
          onOpenExtensions={openExtensions}
          aspect="portrait"
          libraryKeys={libraryKeys}
          queuedKeys={queuedKeys}
          onQueued={handleQueued}
        />
      )}
      renderQueue={(username) => (
        <QueueView username={username} onQueueSummaryChange={handleQueueSummaryChange} />
      )}
      renderExtensions={() => <ExtensionsView onReviewCountChange={setReviewCount} />}
      renderSettings={() => <SettingsView />}
    />
  );
}
