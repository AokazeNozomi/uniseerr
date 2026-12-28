import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { BrowserRouter, Navigate, Route, Routes } from 'react-router-dom';
import { ToastProvider } from '../core/ui/ToastProvider';
import { AccountPage } from '../features/account/AccountPage';
import { AdminSettingsPage } from '../features/admin/AdminSettingsPage';
import { DiscoverPage } from '../features/discover/DiscoverPage';
import { MediaDetailPage } from '../features/discover/MediaDetailPage';
import { ExtensionsPage } from '../features/extensions/ExtensionsPage';
import { LibraryPage } from '../features/library/LibraryPage';
import { RequestsPage } from '../features/requests/RequestsPage';
import { WatchRulesPage } from '../features/watch-rules/WatchRulesPage';
import { AppShell } from './AppShell';
import { AuthGate } from './AuthGate';
import { RouteErrorBoundary } from './RouteErrorBoundary';

const queryClient = new QueryClient({
  defaultOptions: {
    queries: {
      staleTime: 30_000,
      refetchOnWindowFocus: false,
    },
  },
});

export function App() {
  return (
    <QueryClientProvider client={queryClient}>
      <ToastProvider>
        <BrowserRouter>
          <RouteErrorBoundary>
            <AuthGate>
              <AppShell>
                <Routes>
                  <Route path="/" element={<DiscoverPage />} />
                  <Route
                    path="/media/:mediaType/:providerId/:externalId"
                    element={<MediaDetailPage />}
                  />
                  <Route path="/requests" element={<RequestsPage />} />
                  <Route path="/library" element={<LibraryPage />} />
                  <Route path="/watch-rules" element={<WatchRulesPage />} />
                  <Route path="/extensions" element={<ExtensionsPage />} />
                  <Route path="/account" element={<AccountPage />} />
                  <Route path="/settings" element={<AdminSettingsPage />} />
                  <Route path="/settings/:tab" element={<AdminSettingsPage />} />
                  <Route path="*" element={<Navigate to="/" replace />} />
                </Routes>
              </AppShell>
            </AuthGate>
          </RouteErrorBoundary>
        </BrowserRouter>
      </ToastProvider>
    </QueryClientProvider>
  );
}
