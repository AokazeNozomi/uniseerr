import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { render } from '@testing-library/react';
import type { ReactElement } from 'react';
import {
  MemoryRouter,
  useLocation,
  useNavigate,
  type Location,
  type NavigateFunction,
} from 'react-router-dom';
import { ArrApiProvider, arrQueryKeys, ToastProvider, type ArrAuthStatus } from '@uniseerr/arr-ui';
import { api } from '../api/client';

export function createTestQueryClient(): QueryClient {
  return new QueryClient({
    defaultOptions: {
      queries: {
        retry: false,
      },
      mutations: {
        retry: false,
      },
    },
  });
}

export interface RenderWithProvidersOptions {
  queryClient?: QueryClient;
  initialEntries?: string[];
  authStatus?: ArrAuthStatus;
}

function LocationProbe({
  onUpdate,
}: {
  onUpdate: (location: Location, navigate: NavigateFunction) => void;
}) {
  const location = useLocation();
  const navigate = useNavigate();
  onUpdate(location, navigate);
  return null;
}

export function renderWithProviders(
  ui: ReactElement,
  options: RenderWithProvidersOptions = {},
) {
  const queryClient = options.queryClient ?? createTestQueryClient();
  if (options.authStatus !== undefined) {
    queryClient.setQueryData(arrQueryKeys.authStatus, options.authStatus);
  }
  let currentNavigate: NavigateFunction | null = null;
  const router = {
    state: {
      location: {
        pathname: options.initialEntries?.[0]?.split('?')[0] || '/',
        search: options.initialEntries?.[0]?.includes('?')
          ? `?${options.initialEntries[0].split('?')[1]}`
          : '',
        hash: '',
        state: null as unknown,
        key: 'default',
      },
    },
    async navigate(to: string, opts?: { replace?: boolean }) {
      await currentNavigate?.(to, opts);
    },
  };

  const result = render(
    <QueryClientProvider client={queryClient}>
      <ArrApiProvider api={api}>
        <ToastProvider>
          <MemoryRouter initialEntries={options.initialEntries ?? ['/']}>
            <LocationProbe
              onUpdate={(location, navigate) => {
                router.state.location = location;
                currentNavigate = navigate;
              }}
            />
            {ui}
          </MemoryRouter>
        </ToastProvider>
      </ArrApiProvider>
    </QueryClientProvider>,
  );
  return { ...result, queryClient, router };
}
