import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router-dom';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { AuthStatus } from '../core/api/types';
import { AppShell } from './AppShell';
import { AuthGate } from './AuthGate';

function renderWithAuth(
  status: AuthStatus,
  options: { renderShell?: boolean; onRedirect?: (url: string) => void } = {},
) {
  const { renderShell = false, onRedirect } = options;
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
      <MemoryRouter>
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
    expect(ssoLink).toHaveAttribute('href', '/api/v1/auth/oidc/login');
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
    expect(ssoLink).toHaveAttribute('href', '/api/v1/auth/oidc/login');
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
    expect(ssoLink).toHaveAttribute('href', '/api/v1/auth/oidc/login');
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
    expect(ssoLink).toHaveAttribute('href', '/api/v1/auth/oidc/login');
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
      expect(onRedirect).toHaveBeenCalledWith('/api/v1/auth/oidc/login');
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
});
