import { ToastProvider } from '@uniseerr/arr-ui/primitives';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { render, type RenderResult } from '@testing-library/react';
import { MemoryRouter } from 'react-router-dom';
import { AuthGate } from '../app/AuthGate';
import type { AuthStatus, UserRole } from '../core/api/types';

export function createTestQueryClient(): QueryClient {
  return new QueryClient({
    defaultOptions: {
      queries: { retry: false },
      mutations: { retry: false },
    },
  });
}

export function makeAuthStatus({
  id = 'u1',
  username = 'viewer',
  role = 'user',
  allowAdult = false,
  effectiveAllowAdult = allowAdult,
  autoApprove = role === 'admin',
  quotaLimit = role === 'admin' ? 0 : 10,
}: {
  id?: string;
  username?: string;
  role?: UserRole;
  allowAdult?: boolean;
  effectiveAllowAdult?: boolean;
  autoApprove?: boolean;
  quotaLimit?: number;
} = {}): AuthStatus {
  return {
    initialized: true,
    authMode: 'local',
    authenticated: true,
    oidcEnabled: false,
    user: {
      id,
      username,
      role,
      allowAdult,
      autoApprove,
      quotaLimit,
      enabled: true,
    },
    effectiveAllowAdult,
  };
}

export function renderWithProviders(
  ui: React.ReactElement,
  { queryClient = createTestQueryClient() }: { queryClient?: QueryClient } = {},
): RenderResult & { queryClient: QueryClient } {
  const wrapper = ({ children }: { children: React.ReactNode }) => (
    <QueryClientProvider client={queryClient}>
      <ToastProvider>
        <MemoryRouter>{children}</MemoryRouter>
      </ToastProvider>
    </QueryClientProvider>
  );
  const result = render(ui, { wrapper });
  return { ...result, queryClient };
}

export function renderWithAuth(
  ui: React.ReactElement,
  options?: { queryClient?: QueryClient },
): RenderResult & { queryClient: QueryClient } {
  return renderWithProviders(<AuthGate>{ui}</AuthGate>, options);
}
