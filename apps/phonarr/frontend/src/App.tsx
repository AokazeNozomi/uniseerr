import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { useState } from 'react';
import { BrowserRouter, Navigate, Route, Routes } from 'react-router-dom';
import { Disc3 } from 'lucide-react';
import {
  ArrApiProvider,
  ArrAppShell,
  ArrBrowseView,
  ArrExtensionsView,
  ArrQueueView,
  ToastProvider,
} from '@uniseerr/arr-ui';
import { api } from './api/client';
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

export function PhonarrRoutes() {
  return (
    <Routes>
      <Route
        element={
          <ArrAppShell
            appName="Phonarr"
            libraryNoun="audio"
            AppIcon={Disc3}
            accent="amber"
          />
        }
      >
        <Route path="/library" element={<LibraryView />} />
        <Route
          path="/browse"
          element={<ArrBrowseView appName="Phonarr" aspect="landscape" />}
        />
        <Route
          path="/queue"
          element={
            <ArrQueueView
              searchPlaceholder="Search by work title, circle, or RJ code…"
              grabLabel="Queue"
            />
          }
        />
        <Route
          path="/extensions"
          element={
            <ArrExtensionsView
              runnerName="phonarr-runner"
              trustGateName="TrustGate"
              repoUrlPlaceholder="https://example.org/phonarr-extensions/index.json"
              emptyBundlesMessage={
                <>
                  No extension bundles found. Add a repository above to browse available{' '}
                  <code className="text-amber-300">.px</code> bundles.
                </>
              }
              awaitingReviewHint="Bundles cannot execute inside phonarr-runner until you verify their SHA-256 digest and allowed hosts."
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
            <PhonarrRoutes />
          </BrowserRouter>
        </ToastProvider>
      </ArrApiProvider>
    </QueryClientProvider>
  );
}
