import { QueryClientProvider } from '@tanstack/react-query';
import { render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, Route, Routes } from 'react-router-dom';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { AuthGate } from '../../app/AuthGate';
import { ToastProvider } from '../../core/ui/ToastProvider';
import { createTestQueryClient, makeAuthStatus } from '../../test/renderWithAuth';
import { AdminSettingsPage } from './AdminSettingsPage';

function renderSettings(initialPath = '/settings') {
  const queryClient = createTestQueryClient();
  const result = render(
    <QueryClientProvider client={queryClient}>
      <ToastProvider>
        <MemoryRouter initialEntries={[initialPath]}>
          <AuthGate>
            <Routes>
              <Route path="/settings" element={<AdminSettingsPage />} />
              <Route path="/settings/:tab" element={<AdminSettingsPage />} />
            </Routes>
          </AuthGate>
        </MemoryRouter>
      </ToastProvider>
    </QueryClientProvider>,
  );
  return { ...result, queryClient };
}

describe('AdminSettingsPage Instances & Users', () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  it('groups instances, runs Test All, warns on origin change, confirms delete, and updates users per row', async () => {
    const user = userEvent.setup();
    let resolveBobPatch!: (value: Response) => void;

    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ id: 'a1', username: 'admin', role: 'admin' }));
      }
      if (url.endsWith('/api/v1/settings')) {
        return Response.json({
          allowAdultContent: false,
          enabledDomains: ['movie', 'tv', 'anime', 'manga', 'audio'],
          defaultQuota: 10,
          sfwWebhookUrlSet: true,
          adultWebhookUrlSet: false,
          webhookSecretSet: true,
        });
      }
      if (url.endsWith('/api/v1/instances')) {
        return Response.json({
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
            {
              id: 'jf-1',
              name: 'Main Jellyfin',
              kind: 'jellyfin',
              baseUrl: 'http://jellyfin:8096',
              enabled: true,
              isDefault: true,
              apiKeySet: true,
              webhookSecretSet: false,
            },
          ],
        });
      }
      if (url.endsWith('/api/v1/instances/ink-1/test')) {
        return Response.json({ ok: true, message: 'Connected to Inkarr' });
      }
      if (url.endsWith('/api/v1/instances/jf-1/test')) {
        return Response.json({ ok: false, message: 'Connection refused' });
      }
      if (url.endsWith('/api/v1/library/sync') && init?.method === 'POST') {
        return Response.json({
          synced: 14,
          instances: [
            {
              instanceId: 'jf-1',
              instanceName: 'Main Jellyfin',
              kind: 'jellyfin',
              ok: true,
              synced: 14,
            },
          ],
        });
      }
      if (url.endsWith('/api/v1/users/u2') && init?.method === 'PATCH') {
        return new Promise<Response>((resolve) => {
          resolveBobPatch = resolve;
        });
      }
      if (url.endsWith('/api/v1/users')) {
        return Response.json({
          items: [
            {
              id: 'u2',
              username: 'bob',
              role: 'user',
              allowAdult: false,
              autoApprove: false,
              quotaLimit: 5,
              quotaUsed: 2,
              enabled: true,
            },
            {
              id: 'u3',
              username: 'carol',
              role: 'user',
              allowAdult: false,
              autoApprove: false,
              quotaLimit: 8,
              quotaUsed: 1,
              enabled: true,
            },
          ],
        });
      }
      return Response.json({ ok: true });
    });

    renderSettings('/settings');

    expect(await screen.findByText('Adult Content Policy')).toBeInTheDocument();
    expect(screen.getByRole('link', { name: 'API Docs' })).toHaveAttribute('href', '/api-docs');

    await user.click(screen.getByRole('tab', { name: 'Service Instances' }));
    expect(await screen.findByText('Primary Inkarr')).toBeInTheDocument();
    expect(screen.getByRole('heading', { name: 'Acquisition' })).toBeVisible();
    expect(screen.getByRole('heading', { name: 'Media Servers' })).toBeVisible();
    expect(
      fetchMock.mock.calls.some(([url]) => String(url).includes('/api/v1/instances/capabilities')),
    ).toBe(false);

    // Sync Media Servers triggers POST /api/v1/library/sync and reports count.
    await user.click(screen.getByRole('button', { name: 'Sync Media Servers' }));
    expect(await screen.findByText('Synced 14 items')).toBeVisible();
    expect(
      fetchMock.mock.calls.some(
        ([url, init]) => String(url).endsWith('/api/v1/library/sync') && init?.method === 'POST',
      ),
    ).toBe(true);

    // Test All shows live pass/fail summary.
    await user.click(screen.getByRole('button', { name: 'Test All' }));
    expect(await screen.findByRole('status')).toHaveTextContent(
      'Tested 2 instances: 1 passed, 1 failed',
    );

    // Edit modal preserves origin-change warning and secret clearing.
    await user.click(screen.getByRole('button', { name: 'Edit Primary Inkarr' }));
    expect(screen.getByLabelText('Service Type')).toBeDisabled();
    const apiKeyInput = screen.getByLabelText('API Key (write-only)');
    expect(apiKeyInput).toHaveValue('');

    await user.type(screen.getByLabelText('Public URL (optional)'), 'https://inkarr.example.com');
    await user.click(screen.getByRole('switch', { name: '18+ / Adult instance' }));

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

    // Delete uses ConfirmDialog.
    await user.click(screen.getByRole('button', { name: 'Delete Main Jellyfin' }));
    expect(await screen.findByRole('dialog', { name: 'Remove Instance' })).toBeVisible();
    await user.click(screen.getByRole('button', { name: 'Cancel' }));

    // Users tab supports search, quotaUsed / quotaLimit, Enabled toggle, and per-row saving state.
    await user.click(screen.getByRole('tab', { name: 'Users & Quotas' }));
    expect(await screen.findByText('bob')).toBeInTheDocument();
    expect(screen.getByText('2 /')).toBeVisible();

    const bobAdultSwitch = screen.getByRole('switch', { name: 'Allow adult for bob' });
    const carolAdultSwitch = screen.getByRole('switch', { name: 'Allow adult for carol' });
    await user.click(bobAdultSwitch);
    expect(bobAdultSwitch).toBeDisabled();
    expect(carolAdultSwitch).toBeEnabled();

    resolveBobPatch(
      Response.json({
        id: 'u2',
        username: 'bob',
        role: 'user',
        allowAdult: true,
        autoApprove: false,
        quotaLimit: 5,
        quotaUsed: 2,
        enabled: true,
      }),
    );
    await waitFor(() => expect(bobAdultSwitch).toBeEnabled());

    await user.type(screen.getByLabelText('Search users'), 'carol');
    await waitFor(() => {
      expect(screen.getByText('carol')).toBeVisible();
      expect(screen.queryByText('bob')).not.toBeInTheDocument();
    });
  });

  it('supports URL-synced deep link to /settings/instances', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ id: 'a1', username: 'admin', role: 'admin' }));
      }
      if (url.endsWith('/api/v1/instances')) {
        return Response.json({ items: [] });
      }
      return Response.json({ items: [] });
    });

    renderSettings('/settings/instances');
    expect(await screen.findByText('No service instances configured')).toBeVisible();
    expect(screen.getByRole('tab', { name: 'Service Instances' })).toHaveAttribute(
      'aria-selected',
      'true',
    );
  });

  it('shows dirty-state bar with Reset, preserves drafts on refetch, and validates quota', async () => {
    const user = userEvent.setup();
    let patchBody: Record<string, unknown> | null = null;
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ id: 'a1', username: 'admin', role: 'admin' }));
      }
      if (url.endsWith('/api/v1/settings') && init?.method === 'PATCH') {
        patchBody = JSON.parse(String(init.body)) as Record<string, unknown>;
        return Response.json({
          allowAdultContent: patchBody.allowAdultContent,
          enabledDomains: patchBody.enabledDomains,
          defaultQuota: patchBody.defaultQuota,
          sfwWebhookUrlSet: false,
          adultWebhookUrlSet: false,
          webhookSecretSet: false,
        });
      }
      if (url.endsWith('/api/v1/settings')) {
        return Response.json({
          allowAdultContent: false,
          enabledDomains: ['movie'],
          defaultQuota: 10,
          sfwWebhookUrlSet: false,
          adultWebhookUrlSet: false,
          webhookSecretSet: false,
        });
      }
      return Response.json({ items: [] });
    });

    const { queryClient } = renderSettings('/settings');
    const quotaInput = await screen.findByLabelText('Default Weekly Request Quota');
    expect(quotaInput).toHaveValue(10);
    expect(screen.queryByRole('region', { name: 'Unsaved changes' })).not.toBeInTheDocument();

    await user.clear(quotaInput);
    await user.type(quotaInput, '25');
    await user.click(screen.getByRole('switch', { name: 'Allow Adult Content (18+)' }));

    expect(screen.getByRole('region', { name: 'Unsaved changes' })).toBeVisible();

    // Background refetch must not overwrite dirty drafts.
    await queryClient.refetchQueries({ queryKey: ['admin-settings'] });
    expect(quotaInput).toHaveValue(25);
    expect(screen.getByRole('switch', { name: 'Allow Adult Content (18+)' })).toBeChecked();

    // Reset restores saved state and hides dirty bar.
    await user.click(screen.getByRole('button', { name: 'Reset' }));
    expect(quotaInput).toHaveValue(10);
    expect(screen.queryByRole('region', { name: 'Unsaved changes' })).not.toBeInTheDocument();

    // Validate unsafe quota and save valid quota.
    await user.clear(quotaInput);
    await user.type(quotaInput, '99999999999999999999999999');
    await user.click(screen.getByRole('button', { name: 'Save Settings' }));
    expect(await screen.findByRole('alert')).toHaveTextContent('non-negative integer');
    expect(patchBody).toBeNull();

    await user.clear(quotaInput);
    await user.type(quotaInput, '42');
    await user.click(screen.getByRole('switch', { name: 'Allow Adult Content (18+)' }));
    await user.click(screen.getByRole('button', { name: 'Save Settings' }));
    expect(await screen.findByText('Settings saved')).toBeVisible();
    expect(patchBody).toMatchObject({
      allowAdultContent: true,
      enabledDomains: ['movie'],
      defaultQuota: 42,
    });
  });
});
