import { useCallback, useEffect, useState } from 'react';
import { Disc3 } from 'lucide-react';
import { ArrAppShell, ArrBrowseView, type ArrCatalogItem } from '@uniseerr/arr-ui';
import { api } from './api/client';
import type { AuthStatus, CredentialsInput, LibraryWork } from './api/types';
import { countActionableReviews, ExtensionsView } from './views/ExtensionsView';
import { LibraryView } from './views/LibraryView';
import { buildQueueSummary, QueueView, type QueueSummary } from './views/QueueView';
import { SettingsView } from './views/SettingsView';

function mediaKey(providerId: string, externalId: string): string {
  return `${providerId}:${externalId}`;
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
        setLibraryKeys(
          new Set(libraryResult.value.map((work) => mediaKey(work.providerId, work.id))),
        );
      }
      if (queueResult.status === 'fulfilled' && requestsResult.status === 'fulfilled') {
        const summary = buildQueueSummary(queueResult.value, requestsResult.value);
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
      }
      if (extensionsResult.status === 'fulfilled') {
        setReviewCount(countActionableReviews(extensionsResult.value));
      }
    });

    return () => {
      cancelled = true;
    };
  }, [authenticated]);

  const handleGetAuthStatus = useCallback(async (): Promise<AuthStatus> => {
    const status = await api.getAuthStatus();
    setAuthenticated(Boolean(status.authenticated));
    if (!status.authenticated) {
      resetSummary();
    }
    return status;
  }, [resetSummary]);

  const handleSetup = useCallback(async (credentials: CredentialsInput): Promise<AuthStatus> => {
    const status = await api.setup(credentials);
    setAuthenticated(Boolean(status.authenticated));
    return status;
  }, []);

  const handleLogin = useCallback(async (credentials: CredentialsInput): Promise<AuthStatus> => {
    const status = await api.login(credentials);
    setAuthenticated(Boolean(status.authenticated));
    return status;
  }, []);

  const handleLogout = useCallback(async (): Promise<void> => {
    await api.logout();
    setAuthenticated(false);
    resetSummary();
  }, [resetSummary]);

  const handleLibraryLoaded = useCallback((works: readonly LibraryWork[]) => {
    setLibraryKeys(new Set(works.map((work) => mediaKey(work.providerId, work.id))));
  }, []);

  const handleQueued = useCallback((item: ArrCatalogItem) => {
    const key = mediaKey(item.providerId, item.externalId);
    setQueuedKeys((current) => {
      if (current.has(key)) return current;
      const next = new Set(current);
      next.add(key);
      return next;
    });
    setQueueCount((current) => current + 1);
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

  const handleReviewCountChange = useCallback((count: number) => {
    setReviewCount(count);
  }, []);

  return (
    <ArrAppShell
      appName="Phonarr"
      libraryNoun="audio"
      AppIcon={Disc3}
      accent="amber"
      queueCount={queueCount}
      reviewCount={reviewCount}
      getAuthStatus={handleGetAuthStatus}
      setup={handleSetup}
      login={handleLogin}
      logout={handleLogout}
      renderLibrary={() => <LibraryView onWorksLoaded={handleLibraryLoaded} />}
      renderBrowse={(username, openExtensions) => (
        <ArrBrowseView
          appName="Phonarr"
          username={username}
          aspect="landscape"
          libraryKeys={libraryKeys}
          queuedKeys={queuedKeys}
          onQueued={handleQueued}
          onOpenExtensions={openExtensions}
        />
      )}
      renderQueue={(username) => (
        <QueueView username={username} onQueueSummaryChange={handleQueueSummaryChange} />
      )}
      renderExtensions={() => <ExtensionsView onReviewCountChange={handleReviewCountChange} />}
      renderSettings={() => <SettingsView />}
    />
  );
}
