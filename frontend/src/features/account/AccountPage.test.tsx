import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router-dom';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { AuthGate } from '../../app/AuthGate';
import { ToastProvider } from '../../core/ui/ToastProvider';
import { AccountPage } from './AccountPage';

describe('AccountPage DLsite session sync', () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  it('saves DLsite cookie via PUT and renders synced Inkarr/Phonarr status and purchases', async () => {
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
              id: 'u1',
              username: 'alice',
              role: 'user',
              allowAdult: true,
              autoApprove: false,
              quotaLimit: 10,
              enabled: true,
            },
            effectiveAllowAdult: true,
          }),
          { status: 200 },
        );
      }
      if (url.endsWith('/api/v1/users/me/dlsite/session')) {
        return new Response(
          JSON.stringify({
            connected: true,
            cookieHint: '***abc',
            syncedInstances: [
              { instanceId: 'ink-1', instanceName: 'Main Inkarr', kind: 'inkarr', synced: true },
              { instanceId: 'pho-1', instanceName: 'Main Phonarr', kind: 'phonarr', synced: true },
            ],
          }),
          { status: 200 },
        );
      }
      if (url.endsWith('/api/v1/dlsite/purchases')) {
        return new Response(
          JSON.stringify({
            items: [
              {
                workId: 'RJ998877',
                title: 'Purchased Audio Work',
                mediaType: 'audio',
                isAdult: false,
                availabilityStatus: 'available',
              },
            ],
          }),
          { status: 200 },
        );
      }
      if (url.endsWith('/api/v1/users/me/api-keys')) {
        return new Response(JSON.stringify({ items: [] }), { status: 200 });
      }
      return new Response(JSON.stringify({ ok: true }), { status: 200 });
    });

    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } });
    render(
      <QueryClientProvider client={queryClient}>
        <ToastProvider>
          <MemoryRouter>
            <AuthGate>
              <AccountPage />
            </AuthGate>
          </MemoryRouter>
        </ToastProvider>
      </QueryClientProvider>,
    );

    expect(await screen.findByText('Main Inkarr')).toBeInTheDocument();
    expect(screen.getByText('Main Phonarr')).toBeInTheDocument();
    expect(await screen.findByText('Purchased Audio Work')).toBeInTheDocument();

    await user.type(screen.getByLabelText(/DLsite Session Cookie/i), 'adultchecked=1');
    await user.click(screen.getByRole('button', { name: 'Save & Sync Session' }));

    expect(
      fetchMock.mock.calls.some(([url, init]) =>
        String(url).endsWith('/api/v1/users/me/dlsite/session') && init?.method === 'PUT',
      ),
    ).toBe(true);
  });
});
