import { screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { PhonarrRoutes } from '../App';
import { jsonResponse } from '../test/http_fixtures';
import { renderWithProviders } from '../test/renderWithProviders';

function handleEmptyShellFetch(url: string): Response | null {
  if (url === '/api/v1/library?page=1&limit=200') return jsonResponse({ items: [] });
  if (url === '/api/v1/queue') return jsonResponse({ items: [] });
  if (url === '/api/v1/requests') return jsonResponse({ items: [] });
  if (url === '/api/v1/extensions') return jsonResponse({ items: [] });
  return null;
}

describe('Auth gate', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
  });

  it('shows setup form when setupRequired is true and creates admin account', async () => {
    const user = userEvent.setup();
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/auth/status') {
        return jsonResponse({ authMode: 'local', setupRequired: true, authenticated: false });
      }
      if (url === '/api/v1/auth/setup' && init?.method === 'POST') {
        return jsonResponse(
          { authenticated: true, username: 'admin', expiresAt: '2026-12-30T00:00:00Z' },
          201,
        );
      }
      const shell = handleEmptyShellFetch(url);
      if (shell) return shell;
      throw new Error(`Unexpected fetch: ${url}`);
    });

    renderWithProviders(<PhonarrRoutes />, { initialEntries: ['/library'] });

    expect(await screen.findByText('Initial administrator setup')).toBeInTheDocument();
    expect(screen.getByPlaceholderText('At least 10 characters')).toBeInTheDocument();
    await user.type(screen.getByLabelText('Password'), 'shortpass');
    await user.type(screen.getByLabelText('Confirm password'), 'shortpass');
    await user.click(screen.getByRole('button', { name: 'Create admin account' }));
    expect(await screen.findByText('Password must be at least 10 characters.')).toBeInTheDocument();
    expect(fetchMock).not.toHaveBeenCalledWith(
      '/api/v1/auth/setup',
      expect.anything(),
    );

    await user.clear(screen.getByLabelText('Password'));
    await user.clear(screen.getByLabelText('Confirm password'));
    await user.type(screen.getByLabelText('Password'), 'supersecret123');
    await user.type(screen.getByLabelText('Confirm password'), 'supersecret123');
    await user.click(screen.getByRole('button', { name: 'Create admin account' }));

    await waitFor(() => {
      expect(screen.getByRole('heading', { name: 'Library' })).toBeInTheDocument();
    });
    expect(fetchMock).toHaveBeenCalledWith(
      '/api/v1/auth/setup',
      expect.objectContaining({ method: 'POST' }),
    );
  });

  it('shows login form when setupRequired is false and unauthenticated', async () => {
    const user = userEvent.setup();
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/auth/status') {
        return jsonResponse({ authMode: 'local', setupRequired: false, authenticated: false });
      }
      if (url === '/api/v1/auth/login' && init?.method === 'POST') {
        return jsonResponse({
          authenticated: true,
          username: 'curator',
          expiresAt: '2026-12-30T00:00:00Z',
        });
      }
      const shell = handleEmptyShellFetch(url);
      if (shell) return shell;
      throw new Error(`Unexpected fetch: ${url}`);
    });

    renderWithProviders(<PhonarrRoutes />, { initialEntries: ['/library'] });

    expect(await screen.findByRole('button', { name: 'Sign in' })).toBeInTheDocument();
    await user.type(screen.getByLabelText('Username'), 'curator');
    await user.type(screen.getByLabelText('Password'), 'password123');
    await user.click(screen.getByRole('button', { name: 'Sign in' }));

    await waitFor(() => {
      expect(screen.getByRole('heading', { name: 'Library' })).toBeInTheDocument();
    });
    expect(fetchMock).toHaveBeenCalledWith(
      '/api/v1/auth/login',
      expect.objectContaining({ method: 'POST' }),
    );
  });
});
