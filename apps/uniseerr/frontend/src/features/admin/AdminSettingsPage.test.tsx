import { screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { makeAuthStatus, renderWithAuth } from '../../test/renderWithAuth';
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
        return Response.json(makeAuthStatus({ id: 'a1', username: 'admin', role: 'admin' }));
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

    renderWithAuth(<AdminSettingsPage />);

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

  it('preserves dirty drafts on background refetch and keeps defaultQuota as string while retyping', async () => {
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

    const { queryClient } = renderWithAuth(<AdminSettingsPage />);
    const quotaInput = await screen.findByLabelText('Default Weekly Request Quota');
    expect(quotaInput).toHaveValue(10);

    await user.clear(quotaInput);
    expect(quotaInput).toHaveValue(null);
    await user.type(quotaInput, '25');
    await user.click(screen.getByLabelText(/Allow Adult Content/i));

    // Background refetch must not overwrite dirty drafts.
    await queryClient.refetchQueries({ queryKey: ['admin-settings'] });
    expect(quotaInput).toHaveValue(25);
    expect(screen.getByLabelText(/Allow Adult Content/i)).toBeChecked();

    await user.click(screen.getByRole('button', { name: 'Save Settings' }));
    expect(patchBody).toMatchObject({
      allowAdultContent: true,
      enabledDomains: ['movie'],
      defaultQuota: 25,
    });
  });

  it('updates cached settings immediately on save without stale flash and blocks cleared or unsafe quota submit after blur', async () => {
    const user = userEvent.setup();
    let resolveRefetch!: (value: Response) => void;
    let settingsGets = 0;
    const patches: Array<Record<string, unknown>> = [];
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ id: 'a1', username: 'admin', role: 'admin' }));
      }
      if (url.endsWith('/api/v1/settings') && init?.method === 'PATCH') {
        const body = JSON.parse(String(init.body)) as Record<string, unknown>;
        patches.push(body);
        return Response.json({
          allowAdultContent: body.allowAdultContent,
          enabledDomains: body.enabledDomains,
          defaultQuota: body.defaultQuota,
          sfwWebhookUrlSet: false,
          adultWebhookUrlSet: false,
          webhookSecretSet: false,
        });
      }
      if (url.endsWith('/api/v1/settings')) {
        settingsGets += 1;
        if (settingsGets >= 2) {
          return new Promise<Response>((resolve) => {
            resolveRefetch = resolve;
          });
        }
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

    const { queryClient } = renderWithAuth(<AdminSettingsPage />);
    const quotaInput = await screen.findByLabelText('Default Weekly Request Quota');
    const adultToggle = screen.getByLabelText(/Allow Adult Content/i);

    await user.clear(quotaInput);
    await user.tab();
    expect(quotaInput).toHaveValue(null);
    await user.click(screen.getByRole('button', { name: 'Save Settings' }));
    expect(await screen.findByRole('alert')).toHaveTextContent('non-negative integer');
    expect(patches).toHaveLength(0);

    await user.type(quotaInput, '99999999999999999999999999');
    await user.click(screen.getByRole('button', { name: 'Save Settings' }));
    expect(await screen.findByRole('alert')).toHaveTextContent('non-negative integer');
    expect(patches).toHaveLength(0);

    await user.clear(quotaInput);
    await user.type(quotaInput, '42');
    await user.click(adultToggle);
    await user.click(screen.getByRole('button', { name: 'Save Settings' }));

    // Even while post-save refetch is still pending, cache & UI must reflect saved state immediately.
    expect(await screen.findByText('Settings saved')).toBeInTheDocument();
    expect(queryClient.getQueryData(['admin-settings'])).toMatchObject({
      allowAdultContent: true,
      defaultQuota: 42,
    });
    expect(quotaInput).toHaveValue(42);
    expect(adultToggle).toBeChecked();

    resolveRefetch(
      Response.json({
        allowAdultContent: true,
        enabledDomains: ['movie'],
        defaultQuota: 42,
        sfwWebhookUrlSet: false,
        adultWebhookUrlSet: false,
        webhookSecretSet: false,
      }),
    );
  });
});
