import { QueryClientProvider } from '@tanstack/react-query';
import { render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router-dom';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { AuthGate } from '../../app/AuthGate';
import type { AvailableRepoEntry, InstalledExtension } from '../../core/api/types';
import { ToastProvider } from '../../core/ui/ToastProvider';
import { createTestQueryClient, makeAuthStatus } from '../../test/renderWithAuth';
import { ExtensionsPage } from './ExtensionsPage';

function makeInstalledExtension(overrides: Partial<InstalledExtension> = {}): InstalledExtension {
  return {
    id: 'tmdb',
    name: 'TMDB',
    version: '1.0.0',
    description: 'Movies and TV metadata.',
    expectedSha256: 'a'.repeat(64),
    approvedSha256: 'a'.repeat(64),
    status: 'approved',
    isBuiltin: true,
    isApproved: true,
    enabled: true,
    showInDiscover: true,
    configured: true,
    contentRating: 'safe',
    languages: ['en'],
    media: ['movie', 'tv'],
    hosts: ['api.themoviedb.org'],
    covers: ['image.tmdb.org'],
    rails: [],
    settingsSchema: [
      { key: 'apiKey', label: 'API Key', type: 'string', secret: true, required: true },
    ],
    settings: [
      {
        key: 'apiKey',
        label: 'API Key',
        type: 'string',
        secret: true,
        required: true,
        hasValue: true,
        usesEnvFallback: false,
      },
    ],
    installedAt: '2026-01-01T00:00:00Z',
    updatedAt: '2026-01-01T00:00:00Z',
    ...overrides,
  };
}

function makeAvailableEntry(index: number, overrides: Partial<AvailableRepoEntry> = {}): AvailableRepoEntry {
  return {
    repoId: 'repo-1',
    repoName: 'Community Repo',
    id: `ext-${index}`,
    name: `Extension ${String(index).padStart(3, '0')}`,
    version: '1.2.0',
    description: 'Third-party metadata extension.',
    scriptUrl: `https://example.org/ext-${index}.js`,
    sha256: 'b'.repeat(64),
    contentRating: index % 2 === 0 ? 'safe' : 'mixed',
    languages: index === 1 ? ['ja', 'en'] : ['en'],
    media: ['manga'],
    hosts: ['api.example.org'],
    covers: ['covers.example.org'],
    installed: false,
    updateAvailable: false,
    updatedAt: '2026-01-01T00:00:00Z',
    ...overrides,
  };
}

function renderExtensionsPage() {
  const queryClient = createTestQueryClient();
  return {
    queryClient,
    ...render(
      <QueryClientProvider client={queryClient}>
        <ToastProvider>
          <MemoryRouter initialEntries={['/extensions']}>
            <AuthGate>
              <ExtensionsPage />
            </AuthGate>
          </MemoryRouter>
        </ToastProvider>
      </QueryClientProvider>,
    ),
  };
}

describe('ExtensionsPage', () => {
  afterEach(() => {
    vi.restoreAllMocks();
    window.localStorage.clear();
  });

  it('denies non-admin users cleanly', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async () =>
      Response.json(makeAuthStatus({ role: 'user' })),
    );

    renderExtensionsPage();
    expect(await screen.findByText('Administrator Access Required')).toBeInTheDocument();
  });

  it('defaults to Installed, hides raw hashes/hostnames on rows, paginates 50/page, and approves installed extensions', async () => {
    const user = userEvent.setup();
    const installed: InstalledExtension[] = [
      makeInstalledExtension(),
      makeInstalledExtension({
        id: 'anilist',
        name: 'AniList',
        hosts: ['graphql.anilist.co'],
        settingsSchema: [],
        settings: [],
      }),
    ];
    const available = Array.from({ length: 55 }, (_, i) => makeAvailableEntry(i + 1));

    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'admin' }));
      }
      if (url.endsWith('/api/v1/extensions') && (!init?.method || init.method === 'GET')) {
        return Response.json({
          items: installed,
          available,
          repos: [
            {
              id: 'repo-1',
              name: 'Community Repo',
              url: 'https://example.org/index.json',
              enabled: true,
              entryCount: 55,
              createdAt: '2026-01-01T00:00:00Z',
              updatedAt: '2026-01-01T00:00:00Z',
            },
          ],
        });
      }
      if (url.endsWith('/api/v1/extensions/install') && init?.method === 'POST') {
        const pending = makeInstalledExtension({
          id: 'ext-1',
          name: 'Extension 001',
          isBuiltin: false,
          isApproved: false,
          enabled: false,
          status: 'pending_approval',
          expectedSha256: 'c'.repeat(64),
          approvedSha256: undefined,
          hosts: ['api.example.org'],
          covers: ['covers.example.org'],
          settingsSchema: [],
          settings: [],
        });
        installed.push(pending);
        return Response.json(pending, { status: 201 });
      }
      if (url.endsWith('/api/v1/extensions/ext-1/approve') && init?.method === 'POST') {
        const approved = makeInstalledExtension({
          id: 'ext-1',
          name: 'Extension 001',
          isBuiltin: false,
          status: 'approved',
          expectedSha256: 'c'.repeat(64),
          approvedSha256: 'c'.repeat(64),
        });
        return Response.json(approved);
      }
      return Response.json({ ok: true });
    });

    renderExtensionsPage();

    expect(await screen.findByText('TMDB')).toBeInTheDocument();
    expect(screen.getByRole('tab', { name: /Installed/i })).toHaveAttribute('aria-selected', 'true');
    // No raw SHA-256 or hostnames leaked into table rows.
    expect(screen.queryByText('a'.repeat(64))).not.toBeInTheDocument();
    expect(screen.queryByText('api.themoviedb.org')).not.toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Restore Built-ins' })).not.toBeInTheDocument();

    // Switch to Available tab -> 50/page pagination, no "Available" badge next to Install.
    await user.click(screen.getByRole('tab', { name: /Available/i }));
    expect(await screen.findByText('Showing 1–50 of 55')).toBeInTheDocument();
    const firstRow = screen.getByText('Extension 001').closest('tr')!;
    expect(within(firstRow).queryByText('Available')).not.toBeInTheDocument();

    await user.click(screen.getByRole('button', { name: 'Next' }));
    expect(await screen.findByText('Showing 51–55 of 55')).toBeInTheDocument();

    await user.click(screen.getByRole('button', { name: 'Prev' }));
    const installButton = within(screen.getByText('Extension 001').closest('tr')!).getByRole(
      'button',
      { name: 'Install' },
    );
    await user.click(installButton);

    // Trust Gate modal displays full SHA-256 and hosts.
    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).getByText('c'.repeat(64))).toBeInTheDocument();
    expect(within(dialog).getByText('api.example.org')).toBeInTheDocument();
    expect(within(dialog).getByText('covers.example.org')).toBeInTheDocument();

    await user.click(within(dialog).getByRole('button', { name: 'Approve' }));
    await waitFor(() =>
      expect(
        fetchMock.mock.calls.some(
          ([url, init]) =>
            String(url).endsWith('/api/v1/extensions/ext-1/approve') &&
            JSON.parse(String(init?.body)).expectedSha256 === 'c'.repeat(64),
        ),
      ).toBe(true),
    );
  });

  it('preserves untouched secret settings with [REDACTED], allows clearing stored secrets, and shows Restore Built-ins when missing', async () => {
    const user = userEvent.setup();
    let capturedSettingsPayload: Record<string, unknown> | null = null;

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'admin' }));
      }
      if (url.endsWith('/api/v1/extensions') && (!init?.method || init.method === 'GET')) {
        return Response.json({
          items: [
            makeInstalledExtension({
              settingsSchema: [
                { key: 'apiKey', label: 'API Key', type: 'string', secret: true, required: false },
                { key: 'region', label: 'Region', type: 'string', secret: false, required: false },
              ],
              settings: [
                {
                  key: 'apiKey',
                  label: 'API Key',
                  type: 'string',
                  secret: true,
                  required: false,
                  hasValue: true,
                  usesEnvFallback: false,
                },
                {
                  key: 'region',
                  label: 'Region',
                  type: 'string',
                  secret: false,
                  required: false,
                  hasValue: true,
                  usesEnvFallback: false,
                  value: 'US',
                },
              ],
            }),
          ],
          available: [],
          repos: [],
        });
      }
      if (url.endsWith('/api/v1/extensions/tmdb/settings') && (!init?.method || init.method === 'GET')) {
        return Response.json({
          extensionId: 'tmdb',
          fields: [
            {
              key: 'apiKey',
              label: 'API Key',
              type: 'string',
              secret: true,
              required: false,
              hasValue: true,
              usesEnvFallback: false,
            },
            {
              key: 'region',
              label: 'Region',
              type: 'string',
              secret: false,
              required: false,
              hasValue: true,
              usesEnvFallback: false,
              value: 'US',
            },
          ],
        });
      }
      if (url.endsWith('/api/v1/extensions/tmdb/settings') && init?.method === 'PUT') {
        capturedSettingsPayload = JSON.parse(String(init.body)) as Record<string, unknown>;
        return Response.json({ extensionId: 'tmdb', fields: [] });
      }
      if (url.endsWith('/api/v1/extensions/restore-builtins') && init?.method === 'POST') {
        return Response.json({ restored: ['anilist'], items: [makeInstalledExtension()] });
      }
      return Response.json({ ok: true });
    });

    renderExtensionsPage();

    // Missing anilist triggers Restore Built-ins.
    const restoreButton = await screen.findByRole('button', { name: 'Restore Built-ins' });
    await user.click(restoreButton);

    // Open Settings modal for TMDB.
    await user.click(screen.getByRole('button', { name: 'Settings for TMDB' }));
    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).getByText('Configured')).toBeInTheDocument();

    // Save without touching secret -> sends [REDACTED] to preserve stored key.
    await user.click(within(dialog).getByRole('button', { name: 'Save Settings' }));
    await waitFor(() =>
      expect(capturedSettingsPayload).toEqual({
        settings: {
          apiKey: '[REDACTED]',
          region: 'US',
        },
      }),
    );

    // Re-open, clear stored secret -> sends null.
    await user.click(screen.getByRole('button', { name: 'Settings for TMDB' }));
    const reopened = await screen.findByRole('dialog');
    await user.click(within(reopened).getByRole('button', { name: 'Clear API Key' }));
    await user.click(within(reopened).getByRole('button', { name: 'Save Settings' }));
    await waitFor(() =>
      expect(capturedSettingsPayload).toEqual({
        settings: {
          apiKey: null,
          region: 'US',
        },
      }),
    );
  });

  it('warns about tombstone on built-in removal and supports repository add/sync/delete confirmation', async () => {
    const user = userEvent.setup();
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'admin' }));
      }
      if (url.endsWith('/api/v1/extensions') && (!init?.method || init.method === 'GET')) {
        return Response.json({
          items: [makeInstalledExtension()],
          available: [],
          repos: [
            {
              id: 'repo-1',
              name: 'My Repo',
              url: 'https://example.org/repo.json',
              enabled: true,
              entryCount: 10,
              createdAt: '2026-01-01T00:00:00Z',
              updatedAt: '2026-01-01T00:00:00Z',
            },
          ],
        });
      }
      if (url.endsWith('/api/v1/extensions/repos/repo-1') && init?.method === 'DELETE') {
        return new Response(null, { status: 204 });
      }
      return Response.json({ ok: true });
    });

    const { unmount } = renderExtensionsPage();
    await user.click(await screen.findByRole('button', { name: 'Remove TMDB' }));
    expect(await screen.findByText(/tombstone/i)).toBeInTheDocument();
    await user.click(screen.getByRole('button', { name: 'Cancel' }));

    await user.click(screen.getByRole('button', { name: /^Repos\b/i }));
    await user.click(await screen.findByRole('button', { name: 'Delete repository My Repo' }));
    expect(await screen.findByText('Delete repository "My Repo"?')).toBeInTheDocument();

    // Pressing Escape must close only the ConfirmDialog, leaving the Repos modal open.
    await user.keyboard('{Escape}');
    await waitFor(() => {
      expect(screen.queryByText('Delete repository "My Repo"?')).not.toBeInTheDocument();
    });
    expect(screen.getByRole('dialog', { name: 'Extension Repositories' })).toBeInTheDocument();
    unmount();
  });

  it('falls back from Review tab to Installed after approving the last pending extension', async () => {
    const user = userEvent.setup();
    let pendingItem = makeInstalledExtension({
      id: 'pending-ext',
      name: 'Pending Ext',
      status: 'pending_approval',
      isBuiltin: false,
      isApproved: false,
      approvedSha256: undefined,
      enabled: false,
      showInDiscover: false,
    });
    const approvedBuiltin = makeInstalledExtension();

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'admin' }));
      }
      if (url.endsWith('/api/v1/extensions') && (!init?.method || init.method === 'GET')) {
        return Response.json({
          items: [approvedBuiltin, pendingItem],
          available: [],
          repos: [],
        });
      }
      if (url.endsWith('/api/v1/extensions/pending-ext/approve') && init?.method === 'POST') {
        pendingItem = {
          ...pendingItem,
          status: 'approved',
          isApproved: true,
          approvedSha256: pendingItem.expectedSha256,
          enabled: true,
        };
        return Response.json(pendingItem);
      }
      return Response.json({ ok: true });
    });

    renderExtensionsPage();
    await user.click(await screen.findByRole('tab', { name: /^Review\b/i }));
    await user.click(await screen.findByRole('button', { name: 'Review' }));
    await user.click(await screen.findByRole('button', { name: 'Approve' }));

    await waitFor(() => {
      expect(screen.queryByRole('tab', { name: /^Review\b/i })).not.toBeInTheDocument();
      expect(screen.getByRole('tab', { name: /^Installed\b/i })).toHaveAttribute(
        'aria-selected',
        'true',
      );
      expect(screen.getByText('TMDB')).toBeInTheDocument();
    });

    // Installing another pending extension must NOT jump the user back to Review automatically.
    pendingItem = {
      ...pendingItem,
      id: 'pending-ext-2',
      name: 'Pending Ext 2',
      status: 'pending_approval',
      isApproved: false,
      approvedSha256: undefined,
      enabled: false,
    };
    await user.click(screen.getByRole('button', { name: 'Refresh' }));
    await waitFor(() => {
      expect(screen.getByRole('tab', { name: /^Review\b/i })).toBeInTheDocument();
    });
    expect(screen.getByRole('tab', { name: /^Installed\b/i })).toHaveAttribute(
      'aria-selected',
      'true',
    );
  });

  it('disables Save Settings while loading and preserves typed secrets across background refetch', async () => {
    const user = userEvent.setup();
    let resolveInitialSettings!: (response: Response) => void;
    let settingsGetCount = 0;

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'admin' }));
      }
      if (url.endsWith('/api/v1/extensions') && (!init?.method || init.method === 'GET')) {
        return Response.json({
          items: [makeInstalledExtension()],
          available: [],
          repos: [],
        });
      }
      if (url.endsWith('/api/v1/extensions/tmdb/settings')) {
        settingsGetCount += 1;
        if (settingsGetCount === 1) {
          return new Promise<Response>((resolve) => {
            resolveInitialSettings = resolve;
          });
        }
        return Response.json({
          extensionId: 'tmdb',
          fields: [
            {
              key: 'apiKey',
              label: 'API Key',
              type: 'string',
              secret: true,
              required: true,
              hasValue: true,
              usesEnvFallback: false,
            },
          ],
        });
      }
      return Response.json({ ok: true });
    });

    const { queryClient } = renderExtensionsPage();
    await user.click(await screen.findByRole('button', { name: 'Settings for TMDB' }));
    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).getByRole('button', { name: 'Save Settings' })).toBeDisabled();

    resolveInitialSettings(
      Response.json({
        extensionId: 'tmdb',
        fields: [
          {
            key: 'apiKey',
            label: 'API Key',
            type: 'string',
            secret: true,
            required: true,
            hasValue: true,
            usesEnvFallback: false,
          },
        ],
      }),
    );

    const secretInput = await within(dialog).findByLabelText(/API Key/i, { selector: 'input' });
    await user.type(secretInput, 'my-new-secret-key');
    expect(secretInput).toHaveValue('my-new-secret-key');

    // Trigger a background refetch returning fresh metadata while secret edit is unsaved.
    await queryClient.refetchQueries({ queryKey: ['extension-settings', 'tmdb'] });
    await waitFor(() => expect(settingsGetCount).toBeGreaterThanOrEqual(2));
    expect(secretInput).toHaveValue('my-new-secret-key');
  });

  it('shows an error banner, disables Save Settings, and recovers on retry when settings fetch fails', async () => {
    const user = userEvent.setup();
    let settingsAttempts = 0;

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'admin' }));
      }
      if (url.endsWith('/api/v1/extensions') && (!init?.method || init.method === 'GET')) {
        return Response.json({
          items: [makeInstalledExtension()],
          available: [],
          repos: [],
        });
      }
      if (url.endsWith('/api/v1/extensions/tmdb/settings')) {
        settingsAttempts += 1;
        if (settingsAttempts === 1) {
          return Response.json(
            { error: { code: 'server_error', message: 'Settings endpoint failed' } },
            { status: 500 },
          );
        }
        return Response.json({
          extensionId: 'tmdb',
          fields: [
            {
              key: 'apiKey',
              label: 'API Key',
              type: 'string',
              secret: true,
              required: true,
              hasValue: true,
              usesEnvFallback: false,
            },
          ],
        });
      }
      return Response.json({ ok: true });
    });

    renderExtensionsPage();
    await user.click(await screen.findByRole('button', { name: 'Settings for TMDB' }));
    const dialog = await screen.findByRole('dialog');

    expect(await within(dialog).findByText('Settings endpoint failed')).toBeInTheDocument();
    expect(within(dialog).getByRole('button', { name: 'Save Settings' })).toBeDisabled();

    await user.click(within(dialog).getByRole('button', { name: /retry/i }));
    expect(
      await within(dialog).findByLabelText(/API Key/i, { selector: 'input' }),
    ).toBeInTheDocument();
    expect(within(dialog).getByRole('button', { name: 'Save Settings' })).toBeEnabled();
  });

  it('refreshes extensions list and updates open trust modal when approve fails with 409 conflict', async () => {
    const user = userEvent.setup();
    let listCalls = 0;
    const shaV1 = 'a'.repeat(64);
    const shaV2 = 'b'.repeat(64);

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'admin' }));
      }
      if (url.endsWith('/api/v1/extensions') && (!init?.method || init.method === 'GET')) {
        listCalls += 1;
        return Response.json({
          items: [
            makeInstalledExtension({
              id: 'pending-tampered',
              name: 'Tampered Ext',
              expectedSha256: listCalls >= 2 ? shaV2 : shaV1,
              status: 'pending_approval',
              isApproved: false,
              approvedSha256: undefined,
              enabled: false,
              showInDiscover: false,
              lastError: listCalls >= 2 ? 'Manifest upgraded; review new digest.' : undefined,
            }),
          ],
          available: [],
          repos: [],
        });
      }
      if (url.endsWith('/api/v1/extensions/pending-tampered/approve')) {
        return Response.json(
          { error: { code: 'conflict', message: 'Script digest changed on disk' } },
          { status: 409 },
        );
      }
      return Response.json({ ok: true });
    });

    renderExtensionsPage();
    await user.click(await screen.findByRole('button', { name: 'Review' }));
    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).getByText(shaV1)).toBeInTheDocument();
    const initialCalls = listCalls;
    await user.click(await screen.findByRole('button', { name: 'Approve' }));

    expect(await within(dialog).findByText('Script digest changed on disk')).toBeInTheDocument();
    await waitFor(() => expect(listCalls).toBeGreaterThan(initialCalls));
    expect(await within(dialog).findByText(shaV2)).toBeInTheDocument();
    expect(within(dialog).getByText('Script digest changed on disk')).toBeInTheDocument();
  });
});
