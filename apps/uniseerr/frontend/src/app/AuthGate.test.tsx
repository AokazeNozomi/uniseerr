import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { act, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { Link, MemoryRouter, Route, Routes, useLocation } from 'react-router-dom';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { AuthStatus } from '../core/api/types';
import { AppShell } from './AppShell';
import { AuthGate } from './AuthGate';

function renderWithAuth(
  status: AuthStatus,
  options: { renderShell?: boolean; onRedirect?: (url: string) => void; initialEntry?: string } = {},
) {
  const { renderShell = false, onRedirect, initialEntry } = options;
  const entry = initialEntry ?? `${window.location.pathname}${window.location.search}`;
  const queryClient = new QueryClient({
    defaultOptions: { queries: { retry: false } },
  });
  vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
    const url = typeof input === 'string' ? input : input.toString();
    if (url.endsWith('/api/v1/auth/status')) {
      return new Response(JSON.stringify(status), { status: 200 });
    }
    return new Response(JSON.stringify({ ok: true }), { status: 200 });
  });

  return render(
    <QueryClientProvider client={queryClient}>
      <MemoryRouter initialEntries={[entry]}>
        <AuthGate onRedirect={onRedirect}>
          {renderShell ? <AppShell><div>Portal</div></AppShell> : <div>Authenticated</div>}
        </AuthGate>
      </MemoryRouter>
    </QueryClientProvider>,
  );
}

describe('AuthGate', () => {
  afterEach(() => {
    vi.restoreAllMocks();
    window.history.replaceState({}, '', '/');
  });

  it('enforces 10-character minimum password on local initial setup', async () => {
    const user = userEvent.setup();
    renderWithAuth({
      initialized: false,
      authMode: 'local',
      authenticated: false,
      oidcEnabled: false,
      user: null,
      effectiveAllowAdult: false,
    });

    await screen.findByText('Create the initial administrator account');
    await user.type(screen.getByLabelText('Username'), 'admin');
    await user.type(screen.getByLabelText('Password'), 'short');
    await user.click(screen.getByRole('button', { name: 'Create Admin Account' }));

    expect(await screen.findByRole('alert')).toHaveTextContent('at least 10 characters');
  });

  it('renders SSO login button and optional local fallback in oidc mode', async () => {
    renderWithAuth({
      initialized: true,
      authMode: 'oidc',
      authenticated: false,
      oidcEnabled: true,
      allowLocalFallback: true,
      user: null,
      effectiveAllowAdult: false,
    });

    const ssoLink = await screen.findByRole('link', { name: 'Sign in with SSO' });
    expect(ssoLink).toHaveAttribute('href', '/api/v1/auth/oidc/login?redirect=%2F');
    expect(screen.getByLabelText('Password')).toBeInTheDocument();
  });

  it('renders External Authentication Required notice with Retry and zero password inputs', async () => {
    renderWithAuth({
      initialized: true,
      authMode: 'external',
      authenticated: false,
      oidcEnabled: false,
      user: null,
      effectiveAllowAdult: false,
    });

    expect(await screen.findByText('External Authentication Required')).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Retry' })).toBeInTheDocument();
    expect(screen.queryByLabelText('Password')).not.toBeInTheDocument();
  });

  it('renders SSO button and hides local setup form when oidc is uninitialized without fallback', async () => {
    renderWithAuth({
      initialized: false,
      authMode: 'oidc',
      authenticated: false,
      oidcEnabled: true,
      allowLocalFallback: false,
      user: null,
      effectiveAllowAdult: false,
    });

    const ssoLink = await screen.findByRole('link', { name: 'Sign in with SSO' });
    expect(ssoLink).toHaveAttribute('href', '/api/v1/auth/oidc/login?redirect=%2F');
    expect(screen.queryByText('Create the initial administrator account')).not.toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Create Admin Account' })).not.toBeInTheDocument();
    expect(screen.queryByLabelText('Password')).not.toBeInTheDocument();
  });

  it('renders both SSO button and local setup form when oidc is uninitialized with fallback enabled', async () => {
    renderWithAuth({
      initialized: false,
      authMode: 'oidc',
      authenticated: false,
      oidcEnabled: true,
      allowLocalFallback: true,
      user: null,
      effectiveAllowAdult: false,
    });

    const ssoLink = await screen.findByRole('link', { name: 'Sign in with SSO' });
    expect(ssoLink).toHaveAttribute('href', '/api/v1/auth/oidc/login?redirect=%2F');
    expect(screen.getByText('Create the initial administrator account')).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Create Admin Account' })).toBeInTheDocument();
    expect(screen.getByLabelText('Password')).toBeInTheDocument();
  });

  it('displays custom oidcProviderName on the SSO button', async () => {
    renderWithAuth({
      initialized: true,
      authMode: 'oidc',
      authenticated: false,
      oidcEnabled: true,
      oidcProviderName: 'Authelia',
      allowLocalFallback: false,
      user: null,
      effectiveAllowAdult: false,
    });

    const ssoLink = await screen.findByRole('link', { name: 'Sign in with Authelia' });
    expect(ssoLink).toHaveAttribute('href', '/api/v1/auth/oidc/login?redirect=%2F');
  });

  it('auto-redirects once when oidcAutoLogin is true without fallback or error', async () => {
    const onRedirect = vi.fn();
    renderWithAuth(
      {
        initialized: true,
        authMode: 'oidc',
        authenticated: false,
        oidcEnabled: true,
        oidcAutoLogin: true,
        allowLocalFallback: false,
        user: null,
        effectiveAllowAdult: false,
      },
      { onRedirect },
    );

    await waitFor(() => {
      expect(onRedirect).toHaveBeenCalledTimes(1);
      expect(onRedirect).toHaveBeenCalledWith('/api/v1/auth/oidc/login?redirect=%2F');
    });
  });

  it('does not auto-redirect when allowLocalFallback is true', async () => {
    const onRedirect = vi.fn();
    renderWithAuth(
      {
        initialized: true,
        authMode: 'oidc',
        authenticated: false,
        oidcEnabled: true,
        oidcAutoLogin: true,
        allowLocalFallback: true,
        user: null,
        effectiveAllowAdult: false,
      },
      { onRedirect },
    );

    await screen.findByRole('link', { name: 'Sign in with SSO' });
    expect(onRedirect).not.toHaveBeenCalled();
  });

  it('does not auto-redirect when an authentication error is displayed', async () => {
    window.history.replaceState({}, '', '/?error=access_denied');
    const onRedirect = vi.fn();
    renderWithAuth(
      {
        initialized: true,
        authMode: 'oidc',
        authenticated: false,
        oidcEnabled: true,
        oidcAutoLogin: true,
        allowLocalFallback: false,
        user: null,
        effectiveAllowAdult: false,
      },
      { onRedirect },
    );

    expect(await screen.findByRole('alert')).toHaveTextContent(
      'Sign-in was denied by the identity provider.',
    );
    expect(onRedirect).not.toHaveBeenCalled();
  });

  it('ignores unknown arbitrary error query parameters', async () => {
    window.history.replaceState({}, '', '/?error=Untrusted+phishing+text');
    renderWithAuth({
      initialized: true,
      authMode: 'local',
      authenticated: false,
      oidcEnabled: false,
      user: null,
      effectiveAllowAdult: false,
    });

    await screen.findByRole('button', { name: 'Sign In' });
    expect(screen.queryByRole('alert')).not.toBeInTheDocument();
  });

  it('hides Sign out button when authenticated in external mode', async () => {
    renderWithAuth(
      {
        initialized: true,
        authMode: 'external',
        authenticated: true,
        oidcEnabled: false,
        user: {
          id: 'u1',
          username: 'proxyuser',
          role: 'user',
          allowAdult: false,
          autoApprove: false,
          quotaLimit: 5,
          enabled: true,
        },
        effectiveAllowAdult: false,
      },
      { renderShell: true },
    );

    await waitFor(() => expect(screen.getByText('Portal')).toBeInTheDocument());
    expect(screen.queryByRole('button', { name: /sign out/i })).not.toBeInTheDocument();
  });

  it('submits local login, clears non-auth queries on logout (including 401), and refetches on uniseerr:unauthorized', async () => {
    const user = userEvent.setup();
    let authenticated = false;
    let logoutStatus = 204;
    const statusRequests: number[] = [];
    const loggedInStatus: AuthStatus = {
      initialized: true,
      authMode: 'local',
      authenticated: true,
      oidcEnabled: false,
      user: {
        id: 'u1',
        username: 'alice',
        role: 'user',
        allowAdult: false,
        autoApprove: false,
        quotaLimit: 5,
        enabled: true,
      },
      effectiveAllowAdult: false,
    };
    const loggedOutStatus: AuthStatus = {
      initialized: true,
      authMode: 'local',
      authenticated: false,
      oidcEnabled: false,
      user: null,
      effectiveAllowAdult: false,
    };

    const queryClient = new QueryClient({
      defaultOptions: { queries: { retry: false } },
    });
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url.endsWith('/api/v1/auth/status')) {
        statusRequests.push(Date.now());
        return Response.json(authenticated ? loggedInStatus : loggedOutStatus);
      }
      if (url.endsWith('/api/v1/auth/login') && init?.method === 'POST') {
        authenticated = true;
        return Response.json({ user: loggedInStatus.user });
      }
      if (url.endsWith('/api/v1/auth/logout') && init?.method === 'POST') {
        if (logoutStatus === 204) {
          authenticated = false;
          return new Response(null, { status: 204 });
        }
        authenticated = false;
        return Response.json(
          { error: { code: 'unauthorized', message: 'Expired' } },
          { status: 401 },
        );
      }
      return Response.json({ ok: true });
    });

    render(
      <QueryClientProvider client={queryClient}>
        <MemoryRouter>
          <AuthGate>
            <AppShell>
              <div>Portal</div>
            </AppShell>
          </AuthGate>
        </MemoryRouter>
      </QueryClientProvider>,
    );

    // 1. Login submit transitions into authenticated shell and clears stale non-auth cache.
    queryClient.setQueryData(['media-detail'], { items: ['stale'] });
    await screen.findByRole('button', { name: 'Sign In' });
    await user.type(screen.getByLabelText('Username'), 'alice');
    await user.type(screen.getByLabelText('Password'), 'password-1234');
    await user.click(screen.getByRole('button', { name: 'Sign In' }));
    expect(await screen.findByText('Portal')).toBeInTheDocument();
    expect(queryClient.getQueryData(['media-detail'])).toBeUndefined();
    expect(
      fetchMock.mock.calls.some(
        ([url, init]) =>
          String(url).endsWith('/api/v1/auth/login') &&
          JSON.parse(String(init?.body)).password === 'password-1234',
      ),
    ).toBe(true);

    // 2. Logout click (204) clears non-auth queries and refetches auth-status back to sign-in.
    queryClient.setQueryData(['requests'], { items: ['cached'] });
    await user.click(screen.getByRole('button', { name: /sign out/i }));
    expect(await screen.findByRole('button', { name: 'Sign In' })).toBeInTheDocument();
    expect(queryClient.getQueryData(['requests'])).toBeUndefined();

    // 3. Log back in, then expire session so logout returns 401 -> still clears session & refetches.
    await user.clear(screen.getByLabelText('Username'));
    await user.clear(screen.getByLabelText('Password'));
    await user.type(screen.getByLabelText('Username'), 'alice');
    await user.type(screen.getByLabelText('Password'), 'password-1234');
    await user.click(screen.getByRole('button', { name: 'Sign In' }));
    expect(await screen.findByText('Portal')).toBeInTheDocument();
    logoutStatus = 401;
    queryClient.setQueryData(['discover'], { rails: ['old'] });
    await user.click(screen.getByRole('button', { name: /sign out/i }));
    expect(await screen.findByRole('button', { name: 'Sign In' })).toBeInTheDocument();
    expect(queryClient.getQueryData(['discover'])).toBeUndefined();

    // 4. uniseerr:unauthorized clears non-auth cache while refetching auth-status.
    await user.clear(screen.getByLabelText('Username'));
    await user.clear(screen.getByLabelText('Password'));
    await user.type(screen.getByLabelText('Username'), 'alice');
    await user.type(screen.getByLabelText('Password'), 'password-1234');
    await user.click(screen.getByRole('button', { name: 'Sign In' }));
    expect(await screen.findByText('Portal')).toBeInTheDocument();
    queryClient.setQueryData(['extensions'], { items: ['secret'] });
    const countBefore = statusRequests.length;
    authenticated = false;
    window.dispatchEvent(new CustomEvent('uniseerr:unauthorized'));
    expect(await screen.findByRole('button', { name: 'Sign In' })).toBeInTheDocument();
    expect(queryClient.getQueryData(['extensions'])).toBeUndefined();
    expect(statusRequests.length).toBeGreaterThan(countBefore);
  });

  it('preserves typed search query when changing source within 150ms debounce window', async () => {
    const user = userEvent.setup();
    function LocationProbe() {
      const location = useLocation();
      return <div data-testid="location-search">{location.search}</div>;
    }

    const queryClient = new QueryClient({
      defaultOptions: { queries: { retry: false } },
    });
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json({
          initialized: true,
          authMode: 'local',
          authenticated: true,
          oidcEnabled: false,
          user: {
            id: 'u1',
            username: 'alice',
            role: 'user',
            allowAdult: false,
            autoApprove: false,
            quotaLimit: 5,
            enabled: true,
          },
          effectiveAllowAdult: false,
        } satisfies AuthStatus);
      }
      if (url.endsWith('/api/v1/discover/providers')) {
        return Response.json({
          items: [
            {
              id: 'tmdb',
              name: 'TMDB',
              media: ['movie'],
              contentRating: 'safe',
              languages: ['en'],
              rails: [],
              showInDiscover: true,
              isBuiltin: true,
            },
          ],
        });
      }
      return Response.json({ items: [] });
    });

    render(
      <QueryClientProvider client={queryClient}>
        <MemoryRouter initialEntries={['/']}>
          <AuthGate>
            <AppShell>
              <LocationProbe />
            </AppShell>
          </AuthGate>
        </MemoryRouter>
      </QueryClientProvider>,
    );

    const searchBox = await screen.findByPlaceholderText(/search/i);
    await user.type(searchBox, 'nar');
    await user.click(screen.getByRole('button', { name: 'Source filter' }));
    await user.click(await screen.findByRole('option', { name: /TMDB/i }));

    await waitFor(() => {
      expect(screen.getByTestId('location-search').textContent).toContain('provider=tmdb');
      expect(screen.getByTestId('location-search').textContent).toContain('q=nar');
    });
    expect(searchBox).toHaveValue('nar');
  });

  it('does not hijack navigation back to Discover when navigating away within 150ms of typing', async () => {
    function NavProbe() {
      const location = useLocation();
      return (
        <div>
          <Link to="/requests">Go Requests</Link>
          <div data-testid="current-path">
            {location.pathname}
            {location.search}
          </div>
        </div>
      );
    }

    const queryClient = new QueryClient({
      defaultOptions: { queries: { retry: false } },
    });
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json({
          initialized: true,
          authMode: 'local',
          authenticated: true,
          oidcEnabled: false,
          user: {
            id: 'u1',
            username: 'alice',
            role: 'user',
            allowAdult: false,
            autoApprove: false,
            quotaLimit: 5,
            enabled: true,
          },
          effectiveAllowAdult: false,
        } satisfies AuthStatus);
      }
      if (url.endsWith('/api/v1/discover/providers')) {
        return Response.json({ items: [] });
      }
      return Response.json({ items: [] });
    });

    render(
      <QueryClientProvider client={queryClient}>
        <MemoryRouter initialEntries={['/']}>
          <AuthGate>
            <AppShell>
              <Routes>
                <Route path="/" element={<NavProbe />} />
                <Route path="/requests" element={<NavProbe />} />
              </Routes>
            </AppShell>
          </AuthGate>
        </MemoryRouter>
      </QueryClientProvider>,
    );

    const searchBox = await screen.findByPlaceholderText(/search/i);
    vi.useFakeTimers();
    try {
      fireEvent.change(searchBox, { target: { value: 'delayed' } });
      fireEvent.click(screen.getByRole('link', { name: 'Go Requests' }));
      expect(screen.getByTestId('current-path')).toHaveTextContent('/requests');

      await act(async () => {
        vi.advanceTimersByTime(250);
      });
      expect(screen.getByTestId('current-path')).toHaveTextContent('/requests');
    } finally {
      vi.useRealTimers();
    }
  });

  it('shows only Seerr-parity navigation links in sidebar and mobile bar for admins and users', async () => {
    const adminRender = renderWithAuth(
      {
        initialized: true,
        authMode: 'local',
        authenticated: true,
        oidcEnabled: false,
        user: {
          id: 'a1',
          username: 'admin',
          role: 'admin',
          allowAdult: false,
          autoApprove: true,
          quotaLimit: 0,
          enabled: true,
        },
        effectiveAllowAdult: false,
      },
      { renderShell: true },
    );
    await screen.findByText('Portal');

    const adminPrimaryLinks = within(screen.getByRole('navigation', { name: 'Primary' }))
      .getAllByRole('link')
      .map((el) => el.textContent?.trim());
    expect(adminPrimaryLinks).toEqual([
      'Discover',
      'Requests',
      'Issues',
      'Extensions',
      'Account',
      'Settings',
    ]);

    const adminMobileLinks = within(screen.getByRole('navigation', { name: 'Mobile navigation' }))
      .getAllByRole('link')
      .map((el) => el.textContent?.trim());
    expect(adminMobileLinks).toEqual([
      'Discover',
      'Requests',
      'Issues',
      'Extensions',
      'Account',
      'Settings',
    ]);
    expect(screen.queryByRole('link', { name: 'Library' })).not.toBeInTheDocument();
    expect(screen.queryByRole('link', { name: 'Watch Rules' })).not.toBeInTheDocument();
    adminRender.unmount();

    renderWithAuth(
      {
        initialized: true,
        authMode: 'local',
        authenticated: true,
        oidcEnabled: false,
        user: {
          id: 'u1',
          username: 'member',
          role: 'user',
          allowAdult: false,
          autoApprove: false,
          quotaLimit: 10,
          enabled: true,
        },
        effectiveAllowAdult: false,
      },
      { renderShell: true },
    );
    await screen.findByText('Portal');

    const userPrimaryLinks = within(screen.getByRole('navigation', { name: 'Primary' }))
      .getAllByRole('link')
      .map((el) => el.textContent?.trim());
    expect(userPrimaryLinks).toEqual(['Discover', 'Requests', 'Issues', 'Account']);

    const userMobileLinks = within(screen.getByRole('navigation', { name: 'Mobile navigation' }))
      .getAllByRole('link')
      .map((el) => el.textContent?.trim());
    expect(userMobileLinks).toEqual(['Discover', 'Requests', 'Issues', 'Account']);
    expect(screen.queryByRole('link', { name: 'Library' })).not.toBeInTheDocument();
    expect(screen.queryByRole('link', { name: 'Watch Rules' })).not.toBeInTheDocument();
  });

  it('appends encoded redirect query param to OIDC link and auto-login redirect', async () => {
    const onRedirect = vi.fn();
    renderWithAuth(
      {
        initialized: true,
        authMode: 'oidc',
        authenticated: false,
        oidcEnabled: true,
        oidcAutoLogin: true,
        allowLocalFallback: false,
        user: null,
        effectiveAllowAdult: false,
      },
      { onRedirect, initialEntry: '/requests?tab=pending' },
    );

    const expectedUrl = '/api/v1/auth/oidc/login?redirect=%2Frequests%3Ftab%3Dpending';
    const ssoLink = await screen.findByRole('link', { name: 'Sign in with SSO' });
    expect(ssoLink).toHaveAttribute('href', expectedUrl);
    await waitFor(() => {
      expect(onRedirect).toHaveBeenCalledWith(expectedUrl);
    });
  });

  it('strips ?error= from URL after successful local sign-in', async () => {
    const user = userEvent.setup();
    let authenticated = false;
    function SearchProbe() {
      const location = useLocation();
      return <div data-testid="post-login-search">{location.search}</div>;
    }
    const queryClient = new QueryClient({
      defaultOptions: { queries: { retry: false } },
    });
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json({
          initialized: true,
          authMode: 'local',
          authenticated,
          oidcEnabled: false,
          user: authenticated
            ? {
                id: 'u1',
                username: 'alice',
                role: 'user',
                allowAdult: false,
                autoApprove: false,
                quotaLimit: 5,
                enabled: true,
              }
            : null,
          effectiveAllowAdult: false,
        } satisfies AuthStatus);
      }
      if (url.endsWith('/api/v1/auth/login') && init?.method === 'POST') {
        authenticated = true;
        return Response.json({ ok: true });
      }
      return Response.json({ ok: true });
    });

    render(
      <QueryClientProvider client={queryClient}>
        <MemoryRouter initialEntries={['/?error=access_denied&keep=1']}>
          <AuthGate>
            <SearchProbe />
          </AuthGate>
        </MemoryRouter>
      </QueryClientProvider>,
    );

    expect(await screen.findByRole('alert')).toHaveTextContent(
      'Sign-in was denied by the identity provider.',
    );
    await user.type(screen.getByLabelText('Username'), 'alice');
    await user.type(screen.getByLabelText('Password'), 'password-1234');
    await user.click(screen.getByRole('button', { name: 'Sign In' }));

    expect(await screen.findByTestId('post-login-search')).toHaveTextContent('?keep=1');
    expect(screen.getByTestId('post-login-search').textContent).not.toContain('error=');
  });

  it('does not auto-navigate from non-/ routes while typing or clearing global search, and navigates only on Enter', async () => {
    function NavProbe() {
      const location = useLocation();
      return (
        <div>
          <Link to="/">Go Discover</Link>
          <Link to="/requests">Go Requests</Link>
          <div data-testid="current-path">
            {location.pathname}
            {location.search}
          </div>
        </div>
      );
    }

    const queryClient = new QueryClient({
      defaultOptions: { queries: { retry: false } },
    });
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json({
          initialized: true,
          authMode: 'local',
          authenticated: true,
          oidcEnabled: false,
          user: {
            id: 'u1',
            username: 'alice',
            role: 'user',
            allowAdult: false,
            autoApprove: false,
            quotaLimit: 5,
            enabled: true,
          },
          effectiveAllowAdult: false,
        } satisfies AuthStatus);
      }
      return Response.json({ items: [] });
    });

    render(
      <QueryClientProvider client={queryClient}>
        <MemoryRouter initialEntries={['/requests']}>
          <AuthGate>
            <AppShell>
              <Routes>
                <Route path="/" element={<NavProbe />} />
                <Route path="/requests" element={<NavProbe />} />
              </Routes>
            </AppShell>
          </AuthGate>
        </MemoryRouter>
      </QueryClientProvider>,
    );

    const searchBox = await screen.findByPlaceholderText(/search/i);
    vi.useFakeTimers();
    try {
      fireEvent.change(searchBox, { target: { value: 'dune' } });
      await act(async () => {
        vi.advanceTimersByTime(300);
      });
      // Must remain on /requests — no hijack on typing!
      expect(screen.getByTestId('current-path')).toHaveTextContent('/requests');

      // Clearing on /requests clears locally without navigating away.
      fireEvent.click(screen.getByRole('button', { name: 'Clear global search' }));
      await act(async () => {
        vi.advanceTimersByTime(300);
      });
      expect(searchBox).toHaveValue('');
      expect(screen.getByTestId('current-path')).toHaveTextContent('/requests');

      // Explicit submit (Enter) navigates to /?q=matrix.
      fireEvent.change(searchBox, { target: { value: 'matrix' } });
      fireEvent.submit(searchBox.closest('form')!);
      expect(screen.getByTestId('current-path')).toHaveTextContent('/?q=matrix');

      // Navigating away from / clears stale / query text from the input.
      fireEvent.click(screen.getByRole('link', { name: 'Go Requests' }));
      expect(screen.getByTestId('current-path')).toHaveTextContent('/requests');
      expect(searchBox).toHaveValue('');

      // Typing on /requests then navigating back to / must not race or push stale input.
      fireEvent.change(searchBox, { target: { value: 'stale' } });
      fireEvent.click(screen.getByRole('link', { name: 'Go Discover' }));
      await act(async () => {
        vi.advanceTimersByTime(300);
      });
      expect(screen.getByTestId('current-path')).toHaveTextContent(/^\/$/);
      expect(searchBox).toHaveValue('');
    } finally {
      vi.useRealTimers();
    }
  });

  it('deduplicates concurrent uniseerr:unauthorized events into a single in-flight auth-status refetch', async () => {
    let statusCalls = 0;
    let resolveSecondStatus!: (response: Response) => void;
    const queryClient = new QueryClient({
      defaultOptions: { queries: { retry: false } },
    });
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        statusCalls += 1;
        if (statusCalls === 1) {
          return Response.json({
            initialized: true,
            authMode: 'local',
            authenticated: true,
            oidcEnabled: false,
            user: {
              id: 'u1',
              username: 'alice',
              role: 'user',
              allowAdult: false,
              autoApprove: false,
              quotaLimit: 5,
              enabled: true,
            },
            effectiveAllowAdult: false,
          } satisfies AuthStatus);
        }
        return new Promise<Response>((resolve) => {
          resolveSecondStatus = resolve;
        });
      }
      return Response.json({ items: [] });
    });

    render(
      <QueryClientProvider client={queryClient}>
        <MemoryRouter>
          <AuthGate>
            <div>Authenticated</div>
          </AuthGate>
        </MemoryRouter>
      </QueryClientProvider>,
    );

    expect(await screen.findByText('Authenticated')).toBeInTheDocument();
    expect(statusCalls).toBe(1);

    window.dispatchEvent(new CustomEvent('uniseerr:unauthorized'));
    window.dispatchEvent(new CustomEvent('uniseerr:unauthorized'));
    window.dispatchEvent(new CustomEvent('uniseerr:unauthorized'));

    await waitFor(() => expect(statusCalls).toBe(2));
    resolveSecondStatus(
      Response.json({
        initialized: true,
        authMode: 'local',
        authenticated: false,
        oidcEnabled: false,
        user: null,
        effectiveAllowAdult: false,
      } satisfies AuthStatus),
    );
    expect(await screen.findByRole('button', { name: 'Sign In' })).toBeInTheDocument();
    expect(statusCalls).toBe(2);
  });

  it('fetches /api/v1/requests active and pending counts in parallel with limit=1 in AppShell', async () => {
    const requestedUrls: string[] = [];
    let activeResolved = false;
    let pendingResolved = false;
    let resolveActive!: (response: Response) => void;
    let resolvePending!: (response: Response) => void;
    let bothStartedResolve!: () => void;
    const bothStarted = new Promise<void>((resolve) => {
      bothStartedResolve = resolve;
    });

    const queryClient = new QueryClient({
      defaultOptions: { queries: { retry: false } },
    });
    vi.spyOn(globalThis, 'fetch').mockImplementation((input) => {
      const url = String(input);
      requestedUrls.push(url);
      if (url.endsWith('/api/v1/auth/status')) {
        return Promise.resolve(
          Response.json({
            initialized: true,
            authMode: 'local',
            authenticated: true,
            oidcEnabled: false,
            user: {
              id: 'u1',
              username: 'alice',
              role: 'user',
              allowAdult: false,
              autoApprove: false,
              quotaLimit: 5,
              enabled: true,
            },
            effectiveAllowAdult: false,
          } satisfies AuthStatus),
        );
      }
      if (url.includes('/api/v1/requests')) {
        const parsed = new URL(url, 'http://localhost');
        const status = parsed.searchParams.get('status');
        const limit = parsed.searchParams.get('limit');
        if (limit !== '1' || (status !== 'active' && status !== 'pending')) {
          return Promise.resolve(
            Response.json({
              items: [],
              total: 0,
              limit: Number(limit ?? '100'),
              offset: 0,
              hasMore: false,
            }),
          );
        }
        if (status === 'active') {
          activeResolved = true;
          if (activeResolved && pendingResolved) {
            bothStartedResolve();
          }
          return new Promise<Response>((resolve) => {
            resolveActive = resolve;
          });
        }
        if (status === 'pending') {
          pendingResolved = true;
          if (activeResolved && pendingResolved) {
            bothStartedResolve();
          }
          return new Promise<Response>((resolve) => {
            resolvePending = resolve;
          });
        }
      }
      return Promise.resolve(Response.json({ items: [] }));
    });

    render(
      <QueryClientProvider client={queryClient}>
        <MemoryRouter>
          <AuthGate>
            <AppShell>
              <div>Portal</div>
            </AppShell>
          </AuthGate>
        </MemoryRouter>
      </QueryClientProvider>,
    );

    await waitFor(() => {
      expect(requestedUrls.some((url) => url.includes('/api/v1/requests?status=active&limit=1'))).toBe(true);
      expect(requestedUrls.some((url) => url.includes('/api/v1/requests?status=pending&limit=1'))).toBe(true);
    });
    await bothStarted;
    resolveActive(
      Response.json({
        items: [
          {
            id: 'r-active-1',
            mediaType: 'movie',
            providerId: 'tmdb',
            externalId: '1',
            title: 'Active 1',
            status: 'downloading',
            createdAt: '2026-01-01T00:00:00Z',
          },
        ],
        total: 25400,
        limit: 1,
        offset: 0,
        hasMore: true,
      }),
    );
    resolvePending(
      Response.json({
        items: [
          {
            id: 'r-pending-1',
            mediaType: 'movie',
            providerId: 'tmdb',
            externalId: '2',
            title: 'Pending 1',
            status: 'pending',
            createdAt: '2026-01-01T00:00:00Z',
          },
        ],
        total: 123,
        limit: 1,
        offset: 0,
        hasMore: true,
      }),
    );

    expect(await screen.findByLabelText('25523 active requests')).toHaveTextContent('25523');
    expect(requestedUrls.some((url) => url.includes('limit=200'))).toBe(false);
  });
});
