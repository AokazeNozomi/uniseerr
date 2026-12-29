import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { useState } from 'react';
import { BrowserRouter, Navigate, Route, Routes } from 'react-router-dom';
import { BookOpen } from 'lucide-react';
import {
  ArrApiProvider,
  ArrAppShell,
  ArrBrowseView,
  ArrExtensionsView,
  ArrQueueView,
  ToastProvider,
} from '@uniseerr/arr-ui';
import { api } from './api/client';
import { EXTENSION_ECOSYSTEMS } from './api/types';
import { LibraryView } from './views/LibraryView';
import { SettingsView } from './views/SettingsView';

function createQueryClient() {
  return new QueryClient({
    defaultOptions: {
      queries: {
        staleTime: 10_000,
        retry: 1,
      },
    },
  });
}

export function InkarrRoutes() {
  return (
    <Routes>
      <Route
        element={
          <ArrAppShell
            appName="Inkarr"
            libraryNoun="manga"
            AppIcon={BookOpen}
            accent="emerald"
          />
        }
      >
        <Route path="/library" element={<LibraryView />} />
        <Route
          path="/browse"
          element={<ArrBrowseView appName="Inkarr" aspect="portrait" />}
        />
        <Route
          path="/queue"
          element={
            <ArrQueueView
              searchPlaceholder="Search by manga title, author, volume, or RJ code…"
              grabLabel="Grab"
            />
          }
        />
        <Route
          path="/extensions"
          element={
            <ArrExtensionsView
              runnerName="inkarr-runner"
              trustGateName="UnisourceTrustGate"
              ecosystems={EXTENSION_ECOSYSTEMS}
              defaultEcosystem="aidoku"
              awaitingReviewHint="Bundles cannot execute inside inkarr-runner until you verify their SHA-256 digest, ecosystem, and content rating."
              repoUrlPlaceholder="https://example.org/extensions/index.json"
              emptyBundlesMessage="No extension bundles found. Add a repository above to browse available bundles."
            />
          }
        />
        <Route path="/settings" element={<SettingsView />} />
        <Route path="*" element={<Navigate to="/library" replace />} />
      </Route>
    </Routes>
  );
}

export function App() {
  const [queryClient] = useState(createQueryClient);

  return (
    <QueryClientProvider client={queryClient}>
      <ArrApiProvider api={api}>
        <ToastProvider>
          <BrowserRouter>
            <InkarrRoutes />
          </BrowserRouter>
        </ToastProvider>
      </ArrApiProvider>
    </QueryClientProvider>
  );
}
