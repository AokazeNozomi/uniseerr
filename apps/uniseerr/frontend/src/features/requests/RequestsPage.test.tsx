import { screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { makeAuthStatus, renderWithAuth } from '../../test/renderWithAuth';
import { RequestsPage } from './RequestsPage';

describe('RequestsPage', () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  it('allows admin to approve pending requests and disables Cancel on terminal statuses', async () => {
    const user = userEvent.setup();
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ id: 'a1', username: 'admin', role: 'admin' }));
      }
      if (url.endsWith('/api/v1/requests')) {
        return new Response(
          JSON.stringify({
            items: [
              {
                id: 'req-pending',
                mediaType: 'movie',
                providerId: 'tmdb',
                externalId: '100',
                title: 'Pending Movie',
                status: 'pending',
                createdAt: '2026-01-01T00:00:00Z',
              },
              {
                id: 'req-done',
                mediaType: 'anime',
                providerId: 'anilist',
                externalId: '200',
                title: 'Completed Anime',
                status: 'available',
                createdAt: '2026-01-01T00:00:00Z',
              },
            ],
          }),
          { status: 200 },
        );
      }
      return new Response(JSON.stringify({ ok: true }), { status: 200 });
    });

    renderWithAuth(<RequestsPage />);

    expect(await screen.findByText('Pending Movie')).toBeInTheDocument();
    const cancelButtons = screen.getAllByRole('button', { name: 'Cancel' });
    expect(cancelButtons[0]).toBeEnabled();
    expect(cancelButtons[1]).toBeDisabled();

    await user.click(screen.getByRole('button', { name: 'Approve' }));
    expect(
      fetchMock.mock.calls.some(([url, init]) =>
        String(url).endsWith('/api/v1/requests/req-pending/approve') &&
        init?.method === 'POST' &&
        init?.body === '{}',
      ),
    ).toBe(true);

    await user.click(cancelButtons[0]);
    expect(await screen.findByText('Request cancelled')).toBeInTheDocument();
  });

  it('shows an error state with retry when loading requests fails', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ id: 'u1', username: 'member', quotaLimit: 5 }));
      }
      return Response.json(
        { error: { code: 'upstream_error', message: 'Backend unreachable' } },
        { status: 502 },
      );
    });

    renderWithAuth(<RequestsPage />);

    expect(await screen.findByRole('alert')).toHaveTextContent('Backend unreachable');
    expect(screen.getByRole('button', { name: 'Retry' })).toBeVisible();
  });
});
