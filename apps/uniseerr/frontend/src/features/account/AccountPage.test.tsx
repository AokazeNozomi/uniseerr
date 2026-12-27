import { screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { makeAuthStatus, renderWithAuth } from '../../test/renderWithAuth';
import { AccountPage } from './AccountPage';

describe('AccountPage API keys', () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  it('manages personal API keys without bundled store login UI and reports clipboard failures', async () => {
    const user = userEvent.setup();
    let keys = [{ id: 'k1', name: 'Existing Key', prefix: 'us_abc', createdAt: '2026-01-01T00:00:00Z' }];
    const auth = makeAuthStatus({ id: 'u1', username: 'alice', role: 'user', allowAdult: true });

    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(auth);
      }
      if (url.endsWith('/api/v1/users/me/api-keys') && init?.method === 'POST') {
        const body = JSON.parse(String(init.body)) as { name: string };
        const created = {
          id: 'k2',
          name: body.name,
          prefix: 'us_new',
          key: 'us_new_full_secret_token',
          createdAt: '2026-01-02T00:00:00Z',
        };
        keys = [...keys, created];
        return Response.json(created, { status: 201 });
      }
      if (url.endsWith('/api/v1/users/me/api-keys/k1') && init?.method === 'DELETE') {
        keys = keys.filter((entry) => entry.id !== 'k1');
        return new Response(null, { status: 204 });
      }
      if (url.endsWith('/api/v1/users/me/api-keys')) {
        return Response.json({ items: keys });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    renderWithAuth(<AccountPage />);

    expect(await screen.findByText('Existing Key')).toBeInTheDocument();
    expect(screen.queryByText(/Personal provider session/i)).not.toBeInTheDocument();
    expect(screen.queryByText(/Purchased works/i)).not.toBeInTheDocument();
    expect(screen.queryByLabelText('Password')).not.toBeInTheDocument();

    await user.type(screen.getByPlaceholderText(/Key label/i), 'Home Assistant');
    await user.click(screen.getByRole('button', { name: 'Create Key' }));
    expect(await screen.findByText('us_new_full_secret_token')).toBeInTheDocument();

    // Clipboard failure must toast error rather than claiming copied.
    const originalClipboard = navigator.clipboard;
    Object.defineProperty(navigator, 'clipboard', {
      configurable: true,
      value: {
        writeText: vi.fn().mockRejectedValue(new Error('denied')),
      },
    });
    try {
      await user.click(screen.getByRole('button', { name: 'Copy API key' }));
      expect(await screen.findByText(/Failed to copy API key/i)).toBeVisible();
      expect(screen.queryByText('API key copied')).not.toBeInTheDocument();
    } finally {
      Object.defineProperty(navigator, 'clipboard', {
        configurable: true,
        value: originalClipboard,
      });
    }

    await user.click(screen.getByRole('button', { name: 'Revoke Existing Key' }));
    expect(
      fetchMock.mock.calls.some(
        ([url, init]) => String(url).endsWith('/api/v1/users/me/api-keys/k1') && init?.method === 'DELETE',
      ),
    ).toBe(true);
  });
});
