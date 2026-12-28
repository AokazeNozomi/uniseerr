import { screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { PersonalApiKey } from '../../core/api/types';
import { makeAuthStatus, renderWithAuth } from '../../test/renderWithAuth';
import { AccountPage } from './AccountPage';

describe('AccountPage API keys and quota', () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  it('shows quota meter, auto-approve badge, standalone copy, and ConfirmDialog on API key revoke', async () => {
    const user = userEvent.setup();
    let keys: PersonalApiKey[] = [
      {
        id: 'k1',
        name: 'Existing Key',
        prefix: 'us_abc',
        createdAt: '2026-01-01T00:00:00Z',
        lastUsedAt: '2026-02-02T00:00:00Z',
      },
    ];
    const baseAuth = makeAuthStatus({
      id: 'u1',
      username: 'alice',
      role: 'user',
      allowAdult: true,
      autoApprove: true,
      quotaLimit: 10,
    });
    const auth = {
      ...baseAuth,
      user: { ...baseAuth.user!, quotaUsed: 3 },
    };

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
    expect(screen.getByText('3 / 10')).toBeVisible();
    expect(screen.getByText('Auto-Approve')).toBeVisible();
    expect(screen.getByText(/Created /i)).toBeVisible();
    expect(screen.getByText(/Last used /i)).toBeVisible();
    expect(screen.queryByText(/Inkarr/i)).not.toBeInTheDocument();
    expect(screen.queryByText(/Phonarr/i)).not.toBeInTheDocument();
    expect(screen.queryByLabelText('Password')).not.toBeInTheDocument();

    await user.type(screen.getByPlaceholderText(/Key label/i), 'Home Assistant');
    await user.click(screen.getByRole('button', { name: 'Create Key' }));
    expect(await screen.findByText('us_new_full_secret_token')).toBeInTheDocument();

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
    expect(await screen.findByRole('dialog', { name: 'Revoke API Key' })).toBeVisible();
    await user.click(screen.getByRole('button', { name: 'Revoke' }));
    expect(
      fetchMock.mock.calls.some(
        ([url, init]) =>
          String(url).endsWith('/api/v1/users/me/api-keys/k1') && init?.method === 'DELETE',
      ),
    ).toBe(true);
  });

  it('shows loading and error states with retry, disables confirm while pending, and clears revealed key when revoked', async () => {
    const user = userEvent.setup();
    let shouldFail = true;
    let resolveDelete!: (response: Response) => void;
    let keys: Array<{ id: string; name: string; prefix: string; createdAt: string }> = [];

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ id: 'u1', username: 'alice', role: 'user' }));
      }
      if (url.endsWith('/api/v1/users/me/api-keys') && init?.method === 'POST') {
        const created = {
          id: 'k-rev',
          name: 'Temp Key',
          prefix: 'us_tmp',
          key: 'us_tmp_revealed_secret',
          createdAt: '2026-01-02T00:00:00Z',
        };
        keys = [created];
        return Response.json(created, { status: 201 });
      }
      if (url.endsWith('/api/v1/users/me/api-keys/k-rev') && init?.method === 'DELETE') {
        return new Promise<Response>((resolve) => {
          resolveDelete = resolve;
        });
      }
      if (url.endsWith('/api/v1/users/me/api-keys')) {
        if (shouldFail) {
          shouldFail = false;
          return Response.json(
            { error: { code: 'upstream_error', message: 'Key store offline' } },
            { status: 502 },
          );
        }
        return Response.json({ items: keys });
      }
      return Response.json({ items: [] });
    });

    renderWithAuth(<AccountPage />);
    expect(await screen.findByRole('alert')).toHaveTextContent('Key store offline');
    await user.click(screen.getByRole('button', { name: 'Retry' }));
    expect(await screen.findByText('No personal API keys created yet.')).toBeVisible();

    await user.type(screen.getByPlaceholderText(/Key label/i), 'Temp Key');
    await user.click(screen.getByRole('button', { name: 'Create Key' }));
    expect(await screen.findByText('us_tmp_revealed_secret')).toBeVisible();

    await user.click(screen.getByRole('button', { name: 'Revoke Temp Key' }));
    const confirmButton = await screen.findByRole('button', { name: 'Revoke' });
    await user.click(confirmButton);
    expect(confirmButton).toBeDisabled();

    keys = [];
    resolveDelete(new Response(null, { status: 204 }));
    expect(await screen.findByText('API key revoked')).toBeVisible();
    expect(screen.queryByText('us_tmp_revealed_secret')).not.toBeInTheDocument();
  });
});
