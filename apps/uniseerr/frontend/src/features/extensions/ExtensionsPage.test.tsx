import { ToastProvider } from '@uniseerr/arr-ui/primitives';
import { QueryClientProvider } from '@tanstack/react-query';
import { render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, Route, Routes } from 'react-router-dom';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { AuthGate } from '../../app/AuthGate';
import { RequireAdmin } from '../../app/RequireAdmin';
import { invalidateAdultPolicy, invalidateExtensionMutation } from '../../core/api/invalidate';
import type { AvailableRepoEntry, InstalledExtension } from '../../core/api/types';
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

function renderExtensionsPage(initialEntry = '/extensions') {
  const queryClient = createTestQueryClient();
  return {
    queryClient,
    ...render(
      <QueryClientProvider client={queryClient}>
        <ToastProvider>
          <MemoryRouter initialEntries={[initialEntry]}>
            <AuthGate>
              <Routes>
                <Route element={<RequireAdmin />}>
                  <Route path="/extensions" element={<ExtensionsPage />} />
                </Route>
              </Routes>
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

  it('adds a repository with blank name (auto-detected) and reports synced count or syncError', async () => {
    const user = userEvent.setup();
    const capturedBodies: Array<Record<string, unknown>> = [];
    let attempt = 0;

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
      if (url.endsWith('/api/v1/extensions/repos') && init?.method === 'POST') {
        attempt += 1;
        capturedBodies.push(JSON.parse(String(init.body)) as Record<string, unknown>);
        if (attempt === 1) {
          return Response.json(
            {
              id: 'repo-auto',
              name: 'Community Index',
              url: 'https://example.org/community/index.json',
              enabled: true,
              entryCount: 3,
              synced: 3,
              createdAt: '2026-01-01T00:00:00Z',
              updatedAt: '2026-01-01T00:00:00Z',
            },
            { status: 201 },
          );
        }
        return Response.json(
          {
            id: 'repo-fail',
            name: 'broken-feed',
            url: 'https://example.org/broken-feed/index.json',
            enabled: true,
            entryCount: 0,
            synced: 0,
            syncError: 'Repository index request returned HTTP 502.',
            lastError: 'Repository index request returned HTTP 502.',
            createdAt: '2026-01-01T00:00:00Z',
            updatedAt: '2026-01-01T00:00:00Z',
          },
          { status: 201 },
        );
      }
      return Response.json({ ok: true });
    });

    renderExtensionsPage();
    await user.click(await screen.findByRole('button', { name: /^Repos\b/i }));
    await user.click(await screen.findByRole('button', { name: 'Add Repo' }));

    const urlInput = screen.getByLabelText('Index URL');
    await user.type(urlInput, 'https://example.org/community/index.json');
    await user.click(screen.getByRole('button', { name: 'Save Repository' }));

    expect(
      await screen.findByText('Added "Community Index" (3 extensions)'),
    ).toBeInTheDocument();
    expect(capturedBodies[0]).toEqual({
      url: 'https://example.org/community/index.json',
    });
    expect('name' in capturedBodies[0]!).toBe(false);

    // Second add returns 201 with syncError — toast surfaces failure cleanly.
    await user.click(screen.getByRole('button', { name: 'Add Repo' }));
    await user.type(
      screen.getByLabelText('Index URL'),
      'https://example.org/broken-feed/index.json',
    );
    await user.click(screen.getByRole('button', { name: 'Save Repository' }));

    expect(
      await screen.findByText(
        'Added "broken-feed", but sync failed: Repository index request returned HTTP 502.',
      ),
    ).toBeInTheDocument();
    expect(capturedBodies[1]).toEqual({
      url: 'https://example.org/broken-feed/index.json',
    });
    expect('name' in capturedBodies[1]!).toBe(false);
  });

  it('hides the Adult rating filter option when effectiveAllowAdult is false and resets stale selection', async () => {
    const user = userEvent.setup();
    let allowAdult = true;

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(
          makeAuthStatus({ role: 'admin', allowAdult, effectiveAllowAdult: allowAdult }),
        );
      }
      if (url.endsWith('/api/v1/extensions') && (!init?.method || init.method === 'GET')) {
        return Response.json({
          items: [makeInstalledExtension()],
          available: [],
          repos: [],
        });
      }
      return Response.json({ ok: true });
    });

    const { queryClient } = renderExtensionsPage();
    const ratingSelect = await screen.findByLabelText('Rating filter');
    expect(within(ratingSelect).getByRole('option', { name: 'Adult' })).toBeInTheDocument();

    await user.selectOptions(ratingSelect, 'adult');
    expect(ratingSelect).toHaveValue('adult');

    allowAdult = false;
    await queryClient.refetchQueries({ queryKey: ['auth-status'] });

    await waitFor(() => {
      expect(within(ratingSelect).queryByRole('option', { name: 'Adult' })).not.toBeInTheDocument();
      expect(ratingSelect).toHaveValue('');
    });
  });

  it('invalidates extensions, media-detail, and discover-providers queries when adult policy or extensions change', async () => {
    const queryClient = createTestQueryClient();
    const invalidateSpy = vi.spyOn(queryClient, 'invalidateQueries');

    await invalidateAdultPolicy(queryClient);

    expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ['extensions'] });
    expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ['discover-providers'] });
    expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ['extension-settings'] });
    expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ['admin-blocklist'] });
    expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ['admin-override-rules'] });
    expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ['issues'] });
    expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ['issue'] });
    expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ['request-options'] });

    invalidateSpy.mockClear();
    await invalidateExtensionMutation(queryClient, 'tmdb');
    expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ['extensions'] });
    expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ['discover-providers'] });
    expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ['media-detail'] });
    expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ['extension-settings', 'tmdb'] });
  });

  it('hydrates active tab, rating, search, and page filters from URL query params', async () => {
    const available = Array.from({ length: 55 }, (_, i) => makeAvailableEntry(i + 1));
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'admin', allowAdult: true, effectiveAllowAdult: true }));
      }
      if (url.endsWith('/api/v1/extensions')) {
        return Response.json({
          items: [makeInstalledExtension()],
          available,
          repos: [],
        });
      }
      return Response.json({ ok: true });
    });

    renderExtensionsPage('/extensions?tab=available&page=2');
    expect(await screen.findByText('Showing 51–55 of 55')).toBeInTheDocument();
    expect(screen.getByRole('tab', { name: /Available/i })).toHaveAttribute('aria-selected', 'true');
  });

  it('shows VPN proxy routing selector, amber hint when unconfigured, and patches useProxy incl. null reset', async () => {
    const user = userEvent.setup();
    const patchBodies: Array<Record<string, unknown>> = [];

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'admin' }));
      }
      if (url.endsWith('/api/v1/extensions') && (!init?.method || init.method === 'GET')) {
        return Response.json({
          items: [
            makeInstalledExtension({
              id: 'portal-ext',
              name: 'Portal Ext',
              isBuiltin: false,
              jpProxyPolicy: 'preferred',
              useProxy: true,
              effectiveUseProxy: true,
              proxyConfigured: false,
              settingsSchema: [
                { key: 'region', label: 'Region', type: 'string', secret: false, required: false },
              ],
              settings: [
                {
                  key: 'region',
                  label: 'Region',
                  type: 'string',
                  secret: false,
                  required: false,
                  hasValue: true,
                  usesEnvFallback: false,
                  value: 'JP',
                },
              ],
            }),
          ],
          available: [],
          repos: [],
        });
      }
      if (
        url.endsWith('/api/v1/extensions/portal-ext/settings') &&
        (!init?.method || init.method === 'GET')
      ) {
        return Response.json({
          extensionId: 'portal-ext',
          fields: [
            {
              key: 'region',
              label: 'Region',
              type: 'string',
              secret: false,
              required: false,
              hasValue: true,
              usesEnvFallback: false,
              value: 'JP',
            },
          ],
        });
      }
      if (url.endsWith('/api/v1/extensions/portal-ext/settings') && init?.method === 'PUT') {
        return Response.json({ extensionId: 'portal-ext', fields: [] });
      }
      if (url.endsWith('/api/v1/extensions/portal-ext') && init?.method === 'PATCH') {
        patchBodies.push(JSON.parse(String(init.body)) as Record<string, unknown>);
        return Response.json(
          makeInstalledExtension({
            id: 'portal-ext',
            name: 'Portal Ext',
            isBuiltin: false,
            jpProxyPolicy: 'preferred',
            useProxy: null,
            effectiveUseProxy: false,
            proxyConfigured: false,
          }),
        );
      }
      return Response.json({ ok: true });
    });

    renderExtensionsPage();
    await user.click(await screen.findByRole('button', { name: 'Settings for Portal Ext' }));
    const dialog = await screen.findByRole('dialog');

    expect(within(dialog).getByText(/JP_PROXY_URL/i)).toBeInTheDocument();
    const proxySelect = within(dialog).getByLabelText('VPN Proxy Routing');
    expect(proxySelect).toHaveValue('proxy');

    // Change to Default (manifest) -> PATCH sends { useProxy: null }.
    await user.selectOptions(proxySelect, 'default');
    await user.click(within(dialog).getByRole('button', { name: 'Save Settings' }));

    await waitFor(() => {
      expect(patchBodies).toEqual([{ useProxy: null }]);
    });
  });

  it('supports generic Account Sign-In, 422 challenge guidance, and Sign Out', async () => {
    const user = userEvent.setup();
    let signedIn = false;
    let loginAttempt = 0;

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'admin' }));
      }
      if (url.endsWith('/api/v1/extensions') && (!init?.method || init.method === 'GET')) {
        return Response.json({
          items: [
            makeInstalledExtension({
              id: 'portal-auth',
              name: 'Portal Auth',
              isBuiltin: false,
              jpProxyPolicy: 'never',
              proxyConfigured: false,
              authLogin: {
                label: 'Portal Account',
                description: 'Sign in using your account.',
                fields: [
                  { key: 'username', label: 'Username', type: 'text', required: true },
                  { key: 'password', label: 'Password', type: 'secret', required: true },
                ],
                sessionCookieSettingKey: 'sessionCookie',
                signedIn,
              },
              settings: [
                {
                  key: 'sessionCookie',
                  label: 'Session Cookie',
                  type: 'secret',
                  secret: true,
                  required: false,
                  hasValue: signedIn,
                  usesEnvFallback: false,
                },
              ],
            }),
          ],
          available: [],
          repos: [],
        });
      }
      if (url.endsWith('/api/v1/extensions/portal-auth/settings')) {
        return Response.json({
          extensionId: 'portal-auth',
          fields: [
            {
              key: 'sessionCookie',
              label: 'Session Cookie',
              type: 'secret',
              secret: true,
              required: false,
              hasValue: signedIn,
              usesEnvFallback: false,
            },
          ],
        });
      }
      if (url.endsWith('/api/v1/extensions/portal-auth/auth/login') && init?.method === 'POST') {
        loginAttempt += 1;
        if (loginAttempt === 1) {
          return Response.json(
            {
              ok: false,
              challenge: true,
              message: 'Verification challenge required.',
            },
            { status: 422 },
          );
        }
        signedIn = true;
        return Response.json({
          ok: true,
          accountLabel: 'alice_jp',
          fields: [
            {
              key: 'sessionCookie',
              label: 'Session Cookie',
              type: 'secret',
              secret: true,
              required: false,
              hasValue: true,
              usesEnvFallback: false,
            },
          ],
        });
      }
      if (url.endsWith('/api/v1/extensions/portal-auth/auth/logout') && init?.method === 'POST') {
        signedIn = false;
        return Response.json({
          ok: true,
          fields: [
            {
              key: 'sessionCookie',
              label: 'Session Cookie',
              type: 'secret',
              secret: true,
              required: false,
              hasValue: false,
              usesEnvFallback: false,
            },
          ],
        });
      }
      return Response.json({ ok: true });
    });

    renderExtensionsPage();
    await user.click(await screen.findByRole('button', { name: 'Settings for Portal Auth' }));
    const dialog = await screen.findByRole('dialog');

    const userInput = within(dialog).getByLabelText(/Username/i);
    const passInput = within(dialog).getByLabelText(/Password/i);
    expect(passInput).toHaveAttribute('type', 'password');

    await user.type(userInput, 'alice');
    await user.type(passInput, 'secret-pass');
    await user.click(within(dialog).getByRole('button', { name: 'Sign In' }));

    // 422 challenge error shows message + fallback Session Cookie guidance.
    const alert = await within(dialog).findByRole('alert');
    expect(alert).toHaveTextContent('Verification challenge required.');
    expect(alert).toHaveTextContent(/Session Cookie/i);

    // Retry succeeds -> shows emerald Signed in badge and Sign Out button.
    await user.click(within(dialog).getByRole('button', { name: 'Sign In' }));
    expect(await within(dialog).findByText('Signed in')).toBeInTheDocument();
    const signOutBtn = within(dialog).getByRole('button', { name: 'Sign Out' });
    await user.click(signOutBtn);

    // Sign Out clears session and returns to login form.
    expect(await within(dialog).findByRole('button', { name: 'Sign In' })).toBeInTheDocument();
  });

  it('shows Settings button and opens modal for zero-settings extensions with jpProxyPolicy or authLogin', async () => {
    const user = userEvent.setup();
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'admin' }));
      }
      if (url.endsWith('/api/v1/extensions')) {
        return Response.json({
          items: [
            makeInstalledExtension({
              id: 'proxy-only',
              name: 'Proxy Only Ext',
              isBuiltin: false,
              jpProxyPolicy: 'preferred',
              useProxy: null,
              effectiveUseProxy: false,
              proxyConfigured: false,
              settingsSchema: [],
              settings: [],
            }),
            makeInstalledExtension({
              id: 'auth-only',
              name: 'Auth Only Ext',
              isBuiltin: false,
              jpProxyPolicy: 'never',
              settingsSchema: [],
              settings: [],
              authLogin: {
                label: 'Account Login',
                fields: [{ key: 'username', label: 'Username', type: 'text', required: true }],
                sessionCookieSettingKey: 'sessionCookie',
                signedIn: false,
              },
            }),
          ],
          available: [],
          repos: [],
        });
      }
      if (
        url.endsWith('/api/v1/extensions/proxy-only/settings') ||
        url.endsWith('/api/v1/extensions/auth-only/settings')
      ) {
        return Response.json({ extensionId: 'stub', fields: [] });
      }
      return Response.json({ ok: true });
    });

    renderExtensionsPage();

    const proxySettingsBtn = await screen.findByRole('button', {
      name: 'Settings for Proxy Only Ext',
    });
    await user.click(proxySettingsBtn);
    expect(await screen.findByRole('dialog')).toBeInTheDocument();
    await user.keyboard('{Escape}');
    await waitFor(() => expect(screen.queryByRole('dialog')).not.toBeInTheDocument());

    const authSettingsBtn = await screen.findByRole('button', {
      name: 'Settings for Auth Only Ext',
    });
    await user.click(authSettingsBtn);
    expect(await screen.findByRole('dialog')).toBeInTheDocument();
  });

  it('shows Settings gear when proxyConfigured is true, derives live settings target, and drops cleared cookie after in-modal login', async () => {
    const user = userEvent.setup();
    let proxyConfigured = false;
    let savedSettingsPayload: Record<string, unknown> | null = null;
    let signedIn = true;

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'admin' }));
      }
      if (url.endsWith('/api/v1/extensions') && (!init?.method || init.method === 'GET')) {
        return Response.json({
          items: [
            makeInstalledExtension({
              id: 'proxy-cfg-only',
              name: 'Proxy Config Only',
              isBuiltin: false,
              jpProxyPolicy: 'never',
              useProxy: null,
              effectiveUseProxy: false,
              proxyConfigured: true,
              settingsSchema: [],
              settings: [],
            }),
            makeInstalledExtension({
              id: 'live-auth',
              name: 'Live Auth Ext',
              isBuiltin: false,
              jpProxyPolicy: 'preferred',
              useProxy: null,
              effectiveUseProxy: false,
              proxyConfigured,
              authLogin: {
                label: 'Account Login',
                fields: [{ key: 'username', label: 'Username', type: 'text', required: true }],
                sessionCookieSettingKey: 'sessionCookie',
                signedIn,
              },
              settingsSchema: [
                {
                  key: 'sessionCookie',
                  label: 'Session Cookie',
                  type: 'string',
                  secret: true,
                  required: false,
                },
              ],
              settings: [
                {
                  key: 'sessionCookie',
                  label: 'Session Cookie',
                  type: 'string',
                  secret: true,
                  required: false,
                  hasValue: signedIn,
                  usesEnvFallback: false,
                },
              ],
            }),
          ],
          available: [],
          repos: [],
        });
      }
      if (url.endsWith('/api/v1/extensions/live-auth/settings') && (!init?.method || init.method === 'GET')) {
        return Response.json({
          extensionId: 'live-auth',
          fields: [
            {
              key: 'sessionCookie',
              label: 'Session Cookie',
              type: 'string',
              secret: true,
              required: false,
              hasValue: signedIn,
              usesEnvFallback: false,
            },
          ],
        });
      }
      if (url.endsWith('/api/v1/extensions/live-auth/settings') && init?.method === 'PUT') {
        savedSettingsPayload = JSON.parse(String(init.body)) as Record<string, unknown>;
        return Response.json({ extensionId: 'live-auth', fields: [] });
      }
      if (url.endsWith('/api/v1/extensions/live-auth/auth/logout') && init?.method === 'POST') {
        signedIn = false;
        return Response.json({ ok: true, fields: [] });
      }
      if (url.endsWith('/api/v1/extensions/live-auth/auth/login') && init?.method === 'POST') {
        signedIn = true;
        return Response.json({ ok: true, accountLabel: 'alice', fields: [] });
      }
      return Response.json({ ok: true });
    });

    const { queryClient } = renderExtensionsPage();
    expect(
      await screen.findByRole('button', { name: 'Settings for Proxy Config Only' }),
    ).toBeInTheDocument();

    await user.click(screen.getByRole('button', { name: 'Settings for Live Auth Ext' }));
    const dialog = await screen.findByRole('dialog');
    // Unconfigured proxy hint is initially shown.
    expect(within(dialog).getByText(/JP_PROXY_URL/i)).toBeInTheDocument();

    // Updating extensions query live hides the unconfigured proxy hint without closing modal.
    proxyConfigured = true;
    await queryClient.refetchQueries({ queryKey: ['extensions'] });
    await waitFor(() => {
      expect(within(dialog).queryByText(/JP_PROXY_URL/i)).not.toBeInTheDocument();
    });

    // Mark sessionCookie for clear, then sign out & sign back in inside the modal.
    await user.click(within(dialog).getByRole('button', { name: 'Clear Session Cookie' }));
    await user.click(within(dialog).getByRole('button', { name: 'Sign Out' }));
    await user.type(await within(dialog).findByLabelText(/Username/i), 'alice');
    await user.click(within(dialog).getByRole('button', { name: 'Sign In' }));
    expect(await within(dialog).findByText('Signed in')).toBeInTheDocument();

    // Save Settings must NOT send null for sessionCookie after fresh login!
    await user.click(within(dialog).getByRole('button', { name: 'Save Settings' }));
    await waitFor(() => expect(savedSettingsPayload).not.toBeNull());
    const submittedSettings = (
      savedSettingsPayload as unknown as { settings?: Record<string, unknown> }
    ).settings;
    expect(submittedSettings?.sessionCookie).not.toBeNull();
  });

  it('invalidates extension cache when settings save succeeds and proxy update fails', async () => {
    const user = userEvent.setup();
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'admin' }));
      }
      if (url.endsWith('/api/v1/extensions') && (!init?.method || init.method === 'GET')) {
        return Response.json({
          items: [
            makeInstalledExtension({
              id: 'split-ext',
              name: 'Split Ext',
              isBuiltin: false,
              jpProxyPolicy: 'preferred',
              useProxy: null,
              effectiveUseProxy: false,
              proxyConfigured: true,
              settingsSchema: [
                { key: 'region', label: 'Region', type: 'string', secret: false, required: false },
              ],
              settings: [
                {
                  key: 'region',
                  label: 'Region',
                  type: 'string',
                  secret: false,
                  required: false,
                  hasValue: true,
                  usesEnvFallback: false,
                  value: 'JP',
                },
              ],
            }),
          ],
          available: [],
          repos: [],
        });
      }
      if (url.endsWith('/api/v1/extensions/split-ext/settings') && (!init?.method || init.method === 'GET')) {
        return Response.json({
          extensionId: 'split-ext',
          fields: [
            {
              key: 'region',
              label: 'Region',
              type: 'string',
              secret: false,
              required: false,
              hasValue: true,
              usesEnvFallback: false,
              value: 'JP',
            },
          ],
        });
      }
      if (url.endsWith('/api/v1/extensions/split-ext/settings') && init?.method === 'PUT') {
        return Response.json({ extensionId: 'split-ext', fields: [] });
      }
      if (url.endsWith('/api/v1/extensions/split-ext') && init?.method === 'PATCH') {
        return Response.json(
          { error: { code: 'upstream_error', message: 'Proxy update failed' } },
          { status: 500 },
        );
      }
      return Response.json({ ok: true });
    });

    const { queryClient } = renderExtensionsPage();
    const invalidateSpy = vi.spyOn(queryClient, 'invalidateQueries');

    await user.click(await screen.findByRole('button', { name: 'Settings for Split Ext' }));
    const dialog = await screen.findByRole('dialog');
    await user.selectOptions(within(dialog).getByLabelText('VPN Proxy Routing'), 'proxy');
    await user.click(within(dialog).getByRole('button', { name: 'Save Settings' }));

    expect(await within(dialog).findByRole('alert')).toHaveTextContent('Proxy update failed');
    await waitFor(() => {
      expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ['extensions'] });
      expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ['extension-settings', 'split-ext'] });
    });
  });

  it('blocks dismissing ExtensionReposModal while add or sync mutation is pending', async () => {
    const user = userEvent.setup();
    let resolveAdd!: (response: Response) => void;
    let resolveSync!: (response: Response) => void;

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
              entryCount: 1,
              createdAt: '2026-01-01T00:00:00Z',
              updatedAt: '2026-01-01T00:00:00Z',
            },
          ],
        });
      }
      if (url.endsWith('/api/v1/extensions/repos') && init?.method === 'POST') {
        return new Promise<Response>((resolve) => {
          resolveAdd = resolve;
        });
      }
      if (url.endsWith('/api/v1/extensions/repos/repo-1/sync') && init?.method === 'POST') {
        return new Promise<Response>((resolve) => {
          resolveSync = resolve;
        });
      }
      return Response.json({ ok: true });
    });

    renderExtensionsPage();
    await user.click(await screen.findByRole('button', { name: /^Repos\b/i }));
    const dialog = await screen.findByRole('dialog', { name: 'Extension Repositories' });

    // Pending add blocks Escape, close button, and backdrop click.
    await user.click(within(dialog).getByRole('button', { name: 'Add Repo' }));
    await user.type(within(dialog).getByLabelText('Index URL'), 'https://example.org/new.json');
    await user.click(within(dialog).getByRole('button', { name: 'Save Repository' }));
    await user.keyboard('{Escape}');
    expect(screen.getByRole('dialog', { name: 'Extension Repositories' })).toBeInTheDocument();
    expect(within(dialog).getByRole('button', { name: 'Close modal' })).toBeDisabled();
    const addBackdrop = dialog.parentElement!;
    await user.click(addBackdrop);
    expect(screen.getByRole('dialog', { name: 'Extension Repositories' })).toBeInTheDocument();

    resolveAdd(
      Response.json(
        {
          id: 'repo-2',
          name: 'New Repo',
          url: 'https://example.org/new.json',
          enabled: true,
          entryCount: 0,
          createdAt: '2026-01-01T00:00:00Z',
          updatedAt: '2026-01-01T00:00:00Z',
        },
        { status: 201 },
      ),
    );
    await waitFor(() =>
      expect(within(dialog).getByRole('button', { name: 'Close modal' })).toBeEnabled(),
    );

    // Pending sync blocks Escape, close button, and backdrop click.
    await user.click(within(dialog).getByRole('button', { name: 'Sync' }));
    await user.keyboard('{Escape}');
    expect(screen.getByRole('dialog', { name: 'Extension Repositories' })).toBeInTheDocument();
    expect(within(dialog).getByRole('button', { name: 'Close modal' })).toBeDisabled();
    await user.click(dialog.parentElement!);
    expect(screen.getByRole('dialog', { name: 'Extension Repositories' })).toBeInTheDocument();

    resolveSync(
      Response.json({
        repo: {
          id: 'repo-1',
          name: 'My Repo',
          url: 'https://example.org/repo.json',
          enabled: true,
          entryCount: 1,
          createdAt: '2026-01-01T00:00:00Z',
          updatedAt: '2026-01-01T00:00:00Z',
        },
        synced: 1,
      }),
    );
    await waitFor(() =>
      expect(within(dialog).getByRole('button', { name: 'Close modal' })).toBeEnabled(),
    );
  });
});
