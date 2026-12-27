import { screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { makeAuthStatus, renderWithAuth } from '../../test/renderWithAuth';
import { LibraryPage } from './LibraryPage';

function renderLibraryPage(role: 'admin' | 'user') {
  const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
    const url = typeof input === 'string' ? input : input.toString();
    if (url.endsWith('/api/v1/auth/status')) {
      return Response.json(
        makeAuthStatus({
          id: role === 'admin' ? 'a1' : 'u1',
          username: role === 'admin' ? 'admin' : 'alice',
          role,
        }),
      );
    }
    if (url.includes('/api/v1/library/sync')) {
      return new Response(JSON.stringify({ ok: true }), { status: 200 });
    }
    if (url.includes('/api/v1/library')) {
      return new Response(JSON.stringify({ items: [] }), { status: 200 });
    }
    return new Response(JSON.stringify({ ok: true }), { status: 200 });
  });

  renderWithAuth(<LibraryPage />);

  return fetchMock;
}

describe('LibraryPage Sync Library RBAC', () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  it('hides Sync Library button for non-admin users', async () => {
    renderLibraryPage('user');

    expect(await screen.findByText('No synced library items')).toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Sync Library' })).not.toBeInTheDocument();
    expect(
      screen.getByText('Ask an administrator to connect media servers and sync the library.'),
    ).toBeInTheDocument();
  });

  it('shows Sync Library button for admins and calls POST /api/v1/library/sync', async () => {
    const user = userEvent.setup();
    const fetchMock = renderLibraryPage('admin');

    const syncButton = await screen.findByRole('button', { name: 'Sync Library' });
    await user.click(syncButton);

    expect(
      fetchMock.mock.calls.some(
        ([url, init]) => String(url).endsWith('/api/v1/library/sync') && init?.method === 'POST',
      ),
    ).toBe(true);
  });
});
