import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router-dom';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { AuthGate } from '../../app/AuthGate';
import { ToastProvider } from '../../core/ui/ToastProvider';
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
        return new Response(
          JSON.stringify({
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
          }),
          { status: 200 },
        );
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

    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } });
    render(
      <QueryClientProvider client={queryClient}>
        <ToastProvider>
          <MemoryRouter>
            <AuthGate>
              <RequestsPage />
            </AuthGate>
          </MemoryRouter>
        </ToastProvider>
      </QueryClientProvider>,
    );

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
        return Response.json({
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
            quotaLimit: 5,
            enabled: true,
          },
          effectiveAllowAdult: false,
        });
      }
      return Response.json(
        { error: { code: 'upstream_error', message: 'Backend unreachable' } },
        { status: 502 },
      );
    });

    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } });
    render(
      <QueryClientProvider client={queryClient}>
        <ToastProvider>
          <MemoryRouter>
            <AuthGate>
              <RequestsPage />
            </AuthGate>
          </MemoryRouter>
        </ToastProvider>
      </QueryClientProvider>,
    );

    expect(await screen.findByRole('alert')).toHaveTextContent('Backend unreachable');
    expect(screen.getByRole('button', { name: 'Retry' })).toBeVisible();
  });
});
