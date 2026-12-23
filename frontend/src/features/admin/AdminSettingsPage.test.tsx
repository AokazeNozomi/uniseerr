import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router-dom';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { AuthGate } from '../../app/AuthGate';
import { ToastProvider } from '../../core/ui/ToastProvider';
import { AdminSettingsPage } from './AdminSettingsPage';

describe('AdminSettingsPage Instances & Users', () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  it('warns on instance origin change, keeps secrets blank, tests connection, and updates users', async () => {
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
      if (url.endsWith('/api/v1/settings')) {
        return new Response(
          JSON.stringify({
            allowAdultContent: false,
            enabledDomains: ['movie', 'tv', 'anime', 'manga', 'audio'],
            defaultQuota: 10,
            sfwWebhookUrlSet: true,
            adultWebhookUrlSet: false,
            webhookSecretSet: true,
          }),
          { status: 200 },
        );
      }
      if (url.endsWith('/api/v1/instances')) {
        return new Response(
          JSON.stringify({
            items: [
              {
                id: 'ink-1',
                name: 'Primary Inkarr',
                kind: 'inkarr',
                baseUrl: 'http://inkarr-old:8080',
                enabled: true,
                isDefault: true,
                apiKeySet: true,
                webhookSecretSet: true,
              },
            ],
          }),
          { status: 200 },
        );
      }
      if (url.endsWith('/api/v1/instances/ink-1/test')) {
        return new Response(JSON.stringify({ ok: true, message: 'Connected to Inkarr' }), {
          status: 200,
        });
      }
      if (url.endsWith('/api/v1/users')) {
        return new Response(
          JSON.stringify({
            items: [
              {
                id: 'u2',
                username: 'bob',
                role: 'user',
                allowAdult: false,
                autoApprove: false,
                quotaLimit: 5,
                enabled: true,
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
              <AdminSettingsPage />
            </AuthGate>
          </MemoryRouter>
        </ToastProvider>
      </QueryClientProvider>,
    );

    expect(await screen.findByText('Adult Content Policy')).toBeInTheDocument();
    expect(screen.getByRole('link', { name: 'API Docs' })).toHaveAttribute('href', '/api-docs');

    await user.click(screen.getByRole('tab', { name: 'Service Instances' }));
    expect(await screen.findByText('Primary Inkarr')).toBeInTheDocument();

    await user.click(screen.getByRole('button', { name: 'Edit Primary Inkarr' }));
    expect(screen.getByLabelText('Service Type')).toBeDisabled();
    const apiKeyInput = screen.getByLabelText('API Key (write-only)');
    expect(apiKeyInput).toHaveValue('');

    const publicUrlInput = screen.getByLabelText('Public URL (optional)');
    await user.type(publicUrlInput, 'https://inkarr.example.com');
    await user.click(screen.getByLabelText('18+ / Adult instance'));

    const urlInput = screen.getByLabelText('Base URL');
    await user.clear(urlInput);
    await user.type(urlInput, 'http://inkarr-new:8080');
    expect(await screen.findByRole('alert')).toHaveTextContent('Origin change detected');

    await user.type(apiKeyInput, 'new-inkarr-key');
    await user.click(screen.getByLabelText('Clear stored webhook secret'));
    await user.click(screen.getByRole('button', { name: 'Save Changes' }));

    const patchCall = fetchMock.mock.calls.find(
      ([url, init]) => String(url).endsWith('/api/v1/instances/ink-1') && init?.method === 'PATCH',
    );
    expect(patchCall).toBeDefined();
    expect(JSON.parse(String(patchCall?.[1]?.body))).toMatchObject({
      baseUrl: 'http://inkarr-new:8080',
      publicUrl: 'https://inkarr.example.com',
      isAdult: true,
      apiKey: 'new-inkarr-key',
      clearWebhookSecret: true,
    });
    expect(JSON.parse(String(patchCall?.[1]?.body))).not.toHaveProperty('kind');
    expect(JSON.parse(String(patchCall?.[1]?.body))).not.toHaveProperty('webhookSecret');

    await user.click(screen.getByRole('button', { name: 'Test Connection' }));
    expect(
      fetchMock.mock.calls.some(([url, init]) =>
        String(url).endsWith('/api/v1/instances/ink-1/test') &&
        init?.method === 'POST' &&
        init?.body === '{}',
      ),
    ).toBe(true);

    await user.click(screen.getByRole('tab', { name: 'Users & Quotas' }));
    expect(await screen.findByText('bob')).toBeInTheDocument();
    await user.click(screen.getByLabelText('Allow adult for bob'));
    expect(
      fetchMock.mock.calls.some(([url, init]) =>
        String(url).endsWith('/api/v1/users/u2') && init?.method === 'PATCH',
      ),
    ).toBe(true);
  });
});
