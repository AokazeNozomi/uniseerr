import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { render } from '@testing-library/react';
import type { ReactElement } from 'react';
import {
  MemoryRouter,
  Route,
  Routes,
  useLocation,
  useNavigate,
  type Location,
  type NavigateFunction,
} from 'react-router-dom';
import { vi } from 'vitest';
import { createArrBaseApi, type ArrAuthStatus } from '../api';
import { arrQueryKeys, ArrApiProvider, type ArrQueryApi } from '../queries';
import { ToastProvider } from '../Toast';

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

export function createMockArrApi(overrides: Partial<ArrQueryApi> = {}): ArrQueryApi {
  const base = createArrBaseApi();
  return {
    getAuthStatus: base.getAuthStatus,
    setup: base.setup,
    login: base.login,
    logout: base.logout,
    getQueue: vi.fn().mockResolvedValue([]),
    getRequests: vi.fn().mockResolvedValue([]),
    cancelRequest: base.cancelRequest,
    createRequest: base.createRequest,
    searchReleases: base.searchReleases,
    getExtensionRepos: base.getExtensionRepos,
    addExtensionRepo: base.addExtensionRepo,
    deleteExtensionRepo: base.deleteExtensionRepo,
    syncExtensionRepo: base.syncExtensionRepo,
    getExtensions: base.getExtensions,
    installExtension: base.installExtension,
    approveExtension: base.approveExtension,
    disableExtension: base.disableExtension,
    updateExtensionSettings: base.updateExtensionSettings,
    ...overrides,
  };
}

export interface TestRouteDefinition {
  path: string;
  element: ReactElement;
  children?: TestRouteDefinition[];
}

export interface RenderWithProvidersOptions {
  api?: ArrQueryApi;
  queryClient?: QueryClient;
  initialEntries?: string[];
  routePath?: string;
  authStatus?: ArrAuthStatus;
  routes?: TestRouteDefinition[];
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

function renderRouteTree(route: TestRouteDefinition) {
  return (
    <Route key={route.path} path={route.path} element={route.element}>
      {route.children?.map(renderRouteTree)}
    </Route>
  );
}

export function renderWithProviders(
  ui: ReactElement,
  options: RenderWithProvidersOptions = {},
) {
  const queryClient = options.queryClient ?? createTestQueryClient();
  if (options.authStatus !== undefined) {
    queryClient.setQueryData(arrQueryKeys.authStatus, options.authStatus);
  }
  const api = options.api ?? createMockArrApi();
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

  const routeDefinitions = options.routes ?? [
    { path: options.routePath ?? '*', element: ui },
  ];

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
            <Routes>{routeDefinitions.map(renderRouteTree)}</Routes>
          </MemoryRouter>
        </ToastProvider>
      </ArrApiProvider>
    </QueryClientProvider>,
  );
  return { ...result, queryClient, router, api };
}
