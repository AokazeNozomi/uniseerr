import { QueryClientProvider } from '@tanstack/react-query';
import { ToastProvider } from '@uniseerr/arr-ui/primitives';
import { render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, useLocation } from 'react-router-dom';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { createTestQueryClient, makeAuthStatus } from '../test/renderWithAuth';
import { AppRoutes } from './App';
import { AuthGate } from './AuthGate';

function PathProbe() {
  const location = useLocation();
  return <div data-testid="path-probe">{`${location.pathname}${location.search}`}</div>;
}

function renderAppRoute(initialEntry: string, role: 'admin' | 'user' = 'admin') {
  const queryClient = createTestQueryClient();
  vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
    const url = String(input);
    if (url.endsWith('/api/v1/auth/status')) {
      return Response.json(makeAuthStatus({ role, username: role }));
    }
    if (url.endsWith('/api/v1/settings')) {
      return Response.json({
        allowAdultContent: false,
        enabledDomains: ['movie'],
        defaultQuota: 10,
        sfwWebhookUrlSet: false,
        adultWebhookUrlSet: false,
        webhookSecretSet: false,
      });
    }
    if (url.startsWith('/api/v1/discover?')) {
      return Response.json({ rails: [], items: [], hasMoreRails: false });
    }
    return Response.json({ items: [] });
  });

  return render(
    <QueryClientProvider client={queryClient}>
      <ToastProvider>
        <MemoryRouter initialEntries={[initialEntry]}>
          <AuthGate>
            <AppRoutes />
            <PathProbe />
          </AuthGate>
        </MemoryRouter>
      </ToastProvider>
    </QueryClientProvider>,
  );
}

describe('AppRoutes nested routing', () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  it('redirects /settings to /settings/general for admins', async () => {
    renderAppRoute('/settings', 'admin');
    expect(await screen.findByText('Adult Content Policy')).toBeInTheDocument();
    expect(screen.getByTestId('path-probe')).toHaveTextContent('/settings/general');
  });

  it('blocks non-admin users via RequireAdmin on /extensions and /settings/*', async () => {
    const first = renderAppRoute('/extensions', 'user');
    expect(await screen.findByText('Administrator Access Required')).toBeInTheDocument();
    first.unmount();

    renderAppRoute('/settings/instances', 'user');
    expect(await screen.findByText('Administrator Access Required')).toBeInTheDocument();
  });

  it('renders NotFoundPage for unknown top-level routes and invalid /settings/:tab routes', async () => {
    const first = renderAppRoute('/does-not-exist', 'user');
    expect(await screen.findByText('Page not found')).toBeInTheDocument();
    expect(screen.getByRole('link', { name: 'Back to Discover' })).toHaveAttribute('href', '/');
    first.unmount();

    renderAppRoute('/settings/typo', 'admin');
    expect(await screen.findByText('Page not found')).toBeInTheDocument();
  });

  it('keeps sidebar navigation alive when a route throws inside AppShellLayout and recovers on navigation', async () => {
    const user = userEvent.setup();
    const consoleErrorSpy = vi.spyOn(console, 'error').mockImplementation(() => {});

    const queryClient = createTestQueryClient();
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'user' }));
      }
      if (url.startsWith('/api/v1/discover?')) {
        return Response.json({ rails: [], items: [], hasMoreRails: false });
      }
      if (url.startsWith('/api/v1/requests')) {
        return Response.json({ items: 'bad-payload' });
      }
      return Response.json({ items: [] });
    });

    // Render with an invalid mediaType route or throwing child? Force a real render throw via malformed detail response.
    const origFetch = globalThis.fetch;
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      if (url.startsWith('/api/v1/discover/movie/tmdb/boom')) {
        return Response.json({
          mediaType: 'movie',
          providerId: 'tmdb',
          externalId: 'boom',
          title: 'Broken Title',
          mediaServerLinks: 'not-an-array',
        });
      }
      return origFetch(input, init);
    });

    render(
      <QueryClientProvider client={queryClient}>
        <ToastProvider>
          <MemoryRouter initialEntries={['/media/movie/tmdb/boom']}>
            <AuthGate>
              <AppRoutes />
            </AuthGate>
          </MemoryRouter>
        </ToastProvider>
      </QueryClientProvider>,
    );

    expect(await screen.findByRole('alert')).toHaveTextContent('Something went wrong');
    // Sidebar remains mounted and interactive!
    const discoverLink = screen.getByRole('navigation', { name: 'Primary' }).querySelector('a[href="/"]');
    expect(discoverLink).not.toBeNull();
    await user.click(discoverLink!);
    await waitFor(() => {
      expect(screen.getByRole('heading', { name: 'Discover' })).toBeInTheDocument();
    });
    consoleErrorSpy.mockRestore();
  });
});
