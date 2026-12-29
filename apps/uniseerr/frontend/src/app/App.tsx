import { QueryClient, QueryClientProvider, useQueryClient } from '@tanstack/react-query';
import { RouteErrorBoundary, ToastProvider } from '@uniseerr/arr-ui/primitives';
import { useEffect, type ReactNode } from 'react';
import { BrowserRouter, Navigate, Outlet, Route, Routes, useLocation } from 'react-router-dom';
import { AccountPage } from '../features/account/AccountPage';
import { AdminSettingsLayout } from '../features/admin/AdminSettingsLayout';
import { BlocklistSection } from '../features/admin/BlocklistSection';
import { GeneralSettingsSection } from '../features/admin/GeneralSettingsSection';
import { InstancesSection } from '../features/admin/InstancesSection';
import { OverrideRulesSection } from '../features/admin/OverrideRulesSection';
import { UsersSection } from '../features/admin/UsersSection';
import { DiscoverPage } from '../features/discover/DiscoverPage';
import { MediaDetailPage } from '../features/discover/MediaDetailPage';
import { ExtensionsPage } from '../features/extensions/ExtensionsPage';
import { IssuesPage } from '../features/issues/IssuesPage';
import { RequestsPage } from '../features/requests/RequestsPage';
import { AppShell } from './AppShell';
import { AuthGate } from './AuthGate';
import { NotFoundPage } from './NotFoundPage';
import { RequireAdmin } from './RequireAdmin';

const queryClient = new QueryClient({
  defaultOptions: {
    queries: {
      staleTime: 30_000,
      refetchOnWindowFocus: false,
    },
  },
});

function RouterErrorBoundary({ children }: { children: ReactNode }) {
  const location = useLocation();
  return <RouteErrorBoundary resetKey={location.pathname}>{children}</RouteErrorBoundary>;
}

function AppShellLayout() {
  const location = useLocation();
  const activeQueryClient = useQueryClient();

  return (
    <AppShell>
      <RouteErrorBoundary
        resetKey={location.pathname}
        onReset={() => {
          void activeQueryClient.resetQueries({
            predicate: (query) => query.state.status === 'error',
          });
        }}
      >
        <Outlet />
      </RouteErrorBoundary>
    </AppShell>
  );
}

export function AppRoutes() {
  return (
    <Routes>
      <Route element={<AppShellLayout />}>
        <Route path="/" element={<DiscoverPage />} />
        <Route path="/media/:mediaType/:providerId/:externalId" element={<MediaDetailPage />} />
        <Route path="/requests" element={<RequestsPage />} />
        <Route path="/issues" element={<IssuesPage />} />
        <Route path="/account" element={<AccountPage />} />

        <Route element={<RequireAdmin />}>
          <Route path="/extensions" element={<ExtensionsPage />} />
          <Route path="/settings">
            <Route index element={<Navigate to="/settings/general" replace />} />
            <Route element={<AdminSettingsLayout />}>
              <Route path="general" element={<GeneralSettingsSection />} />
              <Route path="instances" element={<InstancesSection />} />
              <Route path="users" element={<UsersSection />} />
              <Route path="overrides" element={<OverrideRulesSection />} />
              <Route path="blocklist" element={<BlocklistSection />} />
            </Route>
            <Route path="*" element={<NotFoundPage />} />
          </Route>
        </Route>

        <Route path="*" element={<NotFoundPage />} />
      </Route>
    </Routes>
  );
}

export function App() {
  useEffect(() => {
    document.documentElement.dataset.accent = 'sky';
  }, []);

  return (
    <QueryClientProvider client={queryClient}>
      <ToastProvider>
        <BrowserRouter>
          <RouterErrorBoundary>
            <AuthGate>
              <AppRoutes />
            </AuthGate>
          </RouterErrorBoundary>
        </BrowserRouter>
      </ToastProvider>
    </QueryClientProvider>
  );
}
