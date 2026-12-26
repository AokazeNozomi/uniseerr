import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router-dom';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { AuthGate } from '../../app/AuthGate';
import { ToastProvider } from '../../core/ui/ToastProvider';
import { AccountPage } from './AccountPage';

describe('AccountPage Provider session sync', () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  it('saves Provider cookie via PUT and renders synced Inkarr/Phonarr status and purchases', async () => {
    const user = userEvent.setup();
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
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
      if (url.endsWith('/api/v1/users/me/providers')) {
        return Response.json({ items: [{ id: 'example', name: 'Example', loginOrigin: 'https://login.example.org' }, { id: 'second', name: 'Second' }, { id: 'local', name: 'Local', localSession: true, verifiedSync: true, loginOrigin: 'https://login.example.org', capabilities: ['login', 'purchases'] }, { id: 'limited', name: 'Limited', accountUnavailable: 'Catalog access only', capabilities: ['search'] }] });
      }
      if (url.endsWith('/example/login')) {
        const body = JSON.parse(String(init?.body));
        return Response.json(body.challenge ? { connected: true } : { challenge: 'step-two' });
      }
      if (url.endsWith('/providers/local/session')) {
        if (init?.method === 'PUT') {
          const payload = JSON.parse(String(init.body));
          if (payload.downloadInstanceId === 'local-1' && payload.downloads !== false) {
            return Response.json({
              saved: true, connected: true, downloadGrant: true,
              syncedInstances: [{ instanceId: 'local-1', instanceName: 'Test receiver', kind: 'inkarr', synced: true, downloads: true }],
            });
          }
          if (payload.downloadInstanceId === 'local-1' && payload.downloads === false) {
            return Response.json({
              saved: true, connected: true, downloadGrant: true,
              syncedInstances: [{ instanceId: 'local-1', instanceName: 'Test receiver', kind: 'inkarr', synced: true, downloads: false }],
            });
          }
        }
        return Response.json({
          saved: true, connected: true, downloadGrant: true,
          syncedInstances: [{ instanceId: 'local-1', instanceName: 'Test receiver', kind: 'inkarr', synced: false, message: 'Not synced' }],
        });
      }
      if (url.endsWith('/providers/local/login')) {
        return Response.json({ error: { code: 'upstream_error', message: 'private diagnostic' } }, { status: 502 });
      }
      if (url.endsWith('/providers/local/purchases')) return Response.json({ items: [] });
      if (url.endsWith('/providers/limited/session')) return Response.json({ saved: true, connected: false, syncedInstances: [] });
      if (url.endsWith('/providers/second/session')) return Response.json({ connected: false, syncedInstances: [] });
      if (url.endsWith('/api/v1/users/me/providers/example/session')) {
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
      if (url.endsWith('/api/v1/users/me/providers/example/purchases')) {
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

    await user.type(screen.getByLabelText('Login ID or email'), 'sample');
    await user.type(screen.getByLabelText('Password'), ' test ');
    await user.click(screen.getByRole('button', { name: 'Sign in' }));
    await user.type(await screen.findByLabelText(/Verification code/), '012345');
    expect(screen.queryByLabelText('Password')).not.toBeInTheDocument();
    await user.click(screen.getByRole('button', { name: 'Verify code' }));
    expect(await screen.findByLabelText('Password')).toHaveValue('');
    expect(fetchMock.mock.calls.filter(([url]) => String(url).endsWith('/example/login'))
      .map(([, init]) => JSON.parse(String(init?.body)))).toEqual([
        { username: 'sample', password: ' test ' },
        { challenge: 'step-two', code: '012345' },
      ]);

    const cookie = screen.getByLabelText(/Provider Session Cookie/i);
    const selector = screen.getByRole('combobox', { name: 'Provider' });
    await user.type(cookie, 'sid=first');
    await user.selectOptions(selector, 'second');
    expect(cookie).toHaveValue('');
    expect(screen.getByRole('button', { name: 'Save & Sync Session' })).toBeDisabled();
    expect(screen.queryByText('Purchased Audio Work')).not.toBeInTheDocument();
    await user.selectOptions(selector, 'local');
    expect(await screen.findByText(/cannot complete two-factor verification/)).toBeInTheDocument();
    expect(await screen.findByRole('button', { name: 'Disconnect' })).toBeEnabled();
    expect(screen.getByLabelText('Password')).toBeInTheDocument();
    expect(screen.queryByLabelText(/Provider Session Cookie/i)).not.toBeInTheDocument();
    expect(await screen.findByText('Test receiver')).toBeInTheDocument();
    await user.click(screen.getByRole('button', { name: 'Sync purchase access' }));
    expect(await screen.findByText(/Some instances could not verify/)).toBeInTheDocument();
    expect(fetchMock.mock.calls.filter(([url, init]) =>
      String(url).endsWith('/local/session') && init?.method === 'PUT')
      .map(([, init]) => JSON.parse(String(init?.body)))).toEqual([{ sync: true }]);
    await user.click(screen.getByRole('button', { name: 'Allow downloads' }));
    expect(fetchMock.mock.calls.filter(([url, init]) =>
      String(url).endsWith('/local/session') && init?.method === 'PUT')
      .map(([, init]) => JSON.parse(String(init?.body)))).toEqual([{ sync: true }, { downloadInstanceId: 'local-1' }]);
    queryClient.setQueryData(['provider-session', 'local'], {
      saved: true, connected: true, downloadGrant: true,
      syncedInstances: [{ instanceId: 'local-1', instanceName: 'Test receiver', kind: 'inkarr', synced: true, downloads: true }],
    });
    await user.click(await screen.findByRole('button', { name: 'Switch to read-only' }));
    expect(fetchMock.mock.calls.filter(([url, init]) =>
      String(url).endsWith('/local/session') && init?.method === 'PUT')
      .map(([, init]) => JSON.parse(String(init?.body)))).toEqual([
        { sync: true },
        { downloadInstanceId: 'local-1' },
        { downloadInstanceId: 'local-1', downloads: false },
      ]);
    await user.type(screen.getByLabelText('Login ID or email'), 'sample');
    await user.type(screen.getByLabelText('Password'), 'sample-password');
    await user.click(screen.getByRole('button', { name: 'Sign in' }));
    expect(await screen.findByText(/could not complete sign-in with the provider/)).toBeInTheDocument();
    expect(screen.queryByText(/private diagnostic|Check your details/)).not.toBeInTheDocument();
    expect(screen.getByLabelText('Password')).toHaveValue('');
    expect(screen.getByRole('button', { name: 'Disconnect' })).toBeEnabled();
    await user.selectOptions(selector, 'limited');
    expect(await screen.findByText('Catalog access only')).toBeInTheDocument();
    expect(screen.queryByLabelText(/Provider Session Cookie/i)).not.toBeInTheDocument();
    expect(screen.queryByLabelText('Password')).not.toBeInTheDocument();
    expect(screen.queryByText('Purchased works')).not.toBeInTheDocument();
    await user.click(await screen.findByRole('button', { name: 'Remove saved session' }));
    expect(fetchMock.mock.calls.some(([url, init]) =>
      String(url).endsWith('/limited/session') && init?.method === 'DELETE')).toBe(true);
    expect(fetchMock.mock.calls.some(([url]) => String(url).endsWith('/limited/purchases'))).toBe(false);
    await user.selectOptions(selector, 'example');
    await user.type(screen.getByLabelText(/Provider Session Cookie/i), 'sid=example');
    await user.click(screen.getByRole('button', { name: 'Save & Sync Session' }));

    expect(
      fetchMock.mock.calls.some(([url, init]) =>
        String(url).endsWith('/api/v1/users/me/providers/example/session') && init?.method === 'PUT',
      ),
    ).toBe(true);
  });
});
