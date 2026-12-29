import { screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { ArrExtensionsView, arrQueryKeys, countActionableReviews } from '@uniseerr/arr-ui';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { EXTENSION_ECOSYSTEMS } from '../api/types';
import { jsonResponse } from '../test/http_fixtures';
import { renderWithProviders } from '../test/renderWithProviders';

function renderExtensionsView() {
  return renderWithProviders(
    <ArrExtensionsView
      runnerName="inkarr-runner"
      trustGateName="UnisourceTrustGate"
      ecosystems={EXTENSION_ECOSYSTEMS}
      defaultEcosystem="aidoku"
      awaitingReviewHint="Bundles cannot execute inside inkarr-runner until you verify their SHA-256 digest, ecosystem, and content rating."
      repoUrlPlaceholder="https://example.org/extensions/index.json"
      emptyBundlesMessage="No extension bundles found. Add a repository above to browse available bundles."
    />,
    { initialEntries: ['/extensions'] },
  );
}

describe('ExtensionsView UnisourceTrustGate', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
    window.localStorage.clear();
  });

  it('adds multi-ecosystem repositories via modal and supports TrustGate review with SHA-256, previous digest, ecosystem, languages, content rating, and expectedSha256 approve', async () => {
    const user = userEvent.setup();
    const sha = 'a1b2c3d4e5f60718293a4b5c6d7e8f90123456789abcdef0123456789abcdef0';
    const prevSha = '0000000000000000000000000000000000000000000000000000000000001111';

    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/extensions/repos' && (!init?.method || init.method === 'GET')) {
        return jsonResponse({
          items: [
            {
              id: 'repo-1',
              name: 'Community Manga Index',
              indexUrl: 'https://example.org/extensions/index.json',
              ecosystem: 'mangayomi',
              enabled: true,
              createdAt: '2026-12-01T00:00:00Z',
            },
          ],
        });
      }
      if (url === '/api/v1/extensions/repos' && init?.method === 'POST') {
        const body = JSON.parse(String(init.body)) as {
          name: string;
          indexUrl: string;
          ecosystem: string;
        };
        return jsonResponse(
          {
            id: 'repo-new',
            name: body.name,
            indexUrl: body.indexUrl,
            ecosystem: body.ecosystem,
            enabled: true,
          },
          201,
        );
      }
      if (url === '/api/v1/extensions') {
        return jsonResponse({
          items: [
            {
              id: 'sample-manga',
              repoId: 'repo-1',
              name: 'Sample Manga Source',
              version: '1.2.0',
              ecosystem: 'mangayomi',
              downloadUrl: 'https://example.org/extensions/sample-manga.js',
              sha256: sha,
              approvedSha256: prevSha,
              languages: ['en', 'ja'],
              contentRating: 'suggestive',
              settings: {},
              status: 'digest_changed',
              installed: true,
              updatedAt: '2026-12-02T00:00:00Z',
            },
          ],
        });
      }
      if (url === '/api/v1/extensions/sample-manga/approve' && init?.method === 'POST') {
        return jsonResponse({
          id: 'sample-manga',
          repoId: 'repo-1',
          name: 'Sample Manga Source',
          version: '1.2.0',
          ecosystem: 'mangayomi',
          downloadUrl: 'https://example.org/extensions/sample-manga.js',
          sha256: sha,
          approvedSha256: sha,
          languages: ['en', 'ja'],
          contentRating: 'suggestive',
          settings: {},
          status: 'approved',
          installed: true,
          updatedAt: '2026-12-03T00:00:00Z',
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    renderExtensionsView();

    expect(await screen.findByText('Sample Manga Source')).toBeInTheDocument();
    expect(screen.getByText('Digest Changed')).toBeInTheDocument();
    expect(screen.queryByText(/JP Proxy:/i)).not.toBeInTheDocument();

    expect(screen.getByRole('tab', { name: /Installed/i })).toHaveAttribute('aria-selected', 'true');

    await user.click(screen.getByRole('button', { name: 'Add Repo' }));
    const repoDialog = screen.getByRole('dialog', { name: 'Add Repository' });
    await user.type(within(repoDialog).getByLabelText('Repository name'), 'Paperback Index');
    await user.type(
      within(repoDialog).getByLabelText('Repository index URL'),
      'https://example.org/paperback/index.json',
    );
    await user.selectOptions(
      within(repoDialog).getByLabelText('Repository ecosystem'),
      'paperback',
    );
    await user.click(within(repoDialog).getByRole('button', { name: 'Add Repository' }));

    await waitFor(() => {
      expect(fetchMock).toHaveBeenCalledWith(
        '/api/v1/extensions/repos',
        expect.objectContaining({
          method: 'POST',
          body: JSON.stringify({
            name: 'Paperback Index',
            indexUrl: 'https://example.org/paperback/index.json',
            ecosystem: 'paperback',
          }),
        }),
      );
    });
    expect(await screen.findByText('Paperback Index')).toBeInTheDocument();

    await user.click(screen.getByRole('button', { name: 'Review Trust Gate' }));

    const dialog = screen.getByRole('dialog', {
      name: 'UnisourceTrustGate — Sample Manga Source',
    });
    expect(within(dialog).getByText('Version 1.2.0 · Status: Digest Changed')).toBeInTheDocument();
    expect(within(dialog).getByText(sha)).toBeInTheDocument();
    expect(within(dialog).getByText(prevSha)).toBeInTheDocument();
    expect(within(dialog).getByText('mangayomi')).toBeInTheDocument();
    expect(within(dialog).getByText('en, ja')).toBeInTheDocument();
    expect(within(dialog).getByText('suggestive')).toBeInTheDocument();
    expect(within(dialog).queryByText('No external hosts declared.')).not.toBeInTheDocument();
    expect(within(dialog).queryByText('Allowed Hosts (egress allowlist)')).not.toBeInTheDocument();
    expect(within(dialog).queryByText(/JP Proxy/i)).not.toBeInTheDocument();

    await user.click(within(dialog).getByRole('button', { name: 'Approve' }));

    await waitFor(() => {
      expect(fetchMock).toHaveBeenCalledWith(
        '/api/v1/extensions/sample-manga/approve',
        expect.objectContaining({
          method: 'POST',
          body: JSON.stringify({ expectedSha256: sha }),
        }),
      );
    });
    const approveCall = fetchMock.mock.calls.find(
      ([url]) => url === '/api/v1/extensions/sample-manga/approve',
    );
    expect(approveCall).toBeDefined();
    expect(new Headers(approveCall?.[1]?.headers).get('Content-Type')).toBe('application/json');
    expect(await screen.findByText('Approved')).toBeInTheDocument();
  });

  it('confirms repository deletion via ConfirmDialog and removes its bundles immediately', async () => {
    const user = userEvent.setup();
    const sha = 'b'.repeat(64);

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/extensions/repos') {
        return jsonResponse({
          items: [
            {
              id: 'repo-1',
              name: 'First Repo',
              indexUrl: 'https://example.org/first/index.json',
              ecosystem: 'aidoku',
              enabled: true,
            },
            {
              id: 'repo-2',
              name: 'Second Repo',
              indexUrl: 'https://example.org/second/index.json',
              ecosystem: 'tachi',
              enabled: true,
            },
          ],
        });
      }
      if (url === '/api/v1/extensions') {
        return jsonResponse({
          items: [
            {
              id: 'bundle-1',
              repoId: 'repo-1',
              name: 'First Bundle',
              version: '1.0.0',
              ecosystem: 'aidoku',
              downloadUrl: 'https://example.org/first/bundle.aix',
              sha256: sha,
              languages: ['en'],
              contentRating: 'safe',
              settings: {},
              status: 'pending_approval',
              installed: false,
            },
            {
              id: 'bundle-2',
              repoId: 'repo-2',
              name: 'Second Bundle',
              version: '2.0.0',
              ecosystem: 'tachi',
              downloadUrl: 'https://example.org/second/bundle.apk',
              sha256: sha,
              languages: ['ja'],
              contentRating: 'safe',
              settings: {},
              status: 'approved',
              installed: true,
            },
          ],
        });
      }
      if (url === '/api/v1/extensions/repos/repo-1' && init?.method === 'DELETE') {
        return jsonResponse({ ok: true });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    renderExtensionsView();

    expect(await screen.findByText('Second Bundle')).toBeInTheDocument();

    await user.click(screen.getByRole('tab', { name: /^All\s*2$/i }));
    expect(screen.getByText('First Bundle')).toBeInTheDocument();
    expect(screen.getByText('Second Bundle')).toBeInTheDocument();

    await user.click(screen.getByRole('button', { name: /Repositories\s+2/i }));
    await user.click(screen.getByRole('button', { name: 'Remove repository First Repo' }));

    const confirmDialog = await screen.findByRole('dialog', { name: 'Remove repository?' });
    await user.click(within(confirmDialog).getByRole('button', { name: 'Remove' }));

    await waitFor(() => {
      expect(screen.queryByText('First Bundle')).not.toBeInTheDocument();
    });
    expect(screen.queryByText('First Repo')).not.toBeInTheDocument();
    expect(screen.getByText('Second Bundle')).toBeInTheDocument();
    expect(screen.getByText('Second Repo')).toBeInTheDocument();
  });

  it('defaults to Available tab when none installed and omits Available badge and raw SHA from table rows', async () => {
    const user = userEvent.setup();
    const sha = 'd'.repeat(64);
    let installed = false;

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/extensions/repos') {
        return jsonResponse({
          items: [
            {
              id: 'repo-1',
              name: 'Multi Eco Repo',
              indexUrl: 'https://example.org/multi/index.json',
              ecosystem: 'mangayomi',
              enabled: true,
            },
          ],
        });
      }
      if (url === '/api/v1/extensions') {
        return jsonResponse({
          items: [
            {
              id: 'uninstalled-bundle',
              repoId: 'repo-1',
              name: 'Uninstalled Source',
              version: '1.0.0',
              ecosystem: 'mangayomi',
              downloadUrl: 'https://example.org/multi/source.js',
              sha256: '',
              status: 'pending_approval',
              languages: ['en'],
              contentRating: 'safe',
              settings: {},
              installed: false,
            },
          ],
        });
      }
      if (url === '/api/v1/extensions/uninstalled-bundle/install' && init?.method === 'POST') {
        installed = true;
        return jsonResponse({
          id: 'uninstalled-bundle',
          repoId: 'repo-1',
          name: 'Uninstalled Source',
          version: '1.0.0',
          ecosystem: 'mangayomi',
          downloadUrl: 'https://example.org/multi/source.js',
          sha256: sha,
          status: 'pending_approval',
          languages: ['en'],
          contentRating: 'safe',
          settings: {},
          installed,
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    renderExtensionsView();

    expect(await screen.findByText('Uninstalled Source')).toBeInTheDocument();
    expect(screen.getByRole('tab', { name: /Available/i })).toHaveAttribute('aria-selected', 'true');

    const table = screen.getByRole('table');
    expect(within(table).queryByText('Available')).not.toBeInTheDocument();
    expect(within(table).queryByText('SHA-256 verified on install')).not.toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Review Trust Gate' })).not.toBeInTheDocument();
    expect(screen.queryByText(/allowed hosts?/i)).not.toBeInTheDocument();

    await user.click(screen.getByRole('button', { name: 'Install' }));

    const dialog = await screen.findByRole('dialog', {
      name: 'UnisourceTrustGate — Uninstalled Source',
    });
    expect(within(dialog).getByText(sha)).toBeInTheDocument();
    expect(within(dialog).getByRole('button', { name: 'Approve' })).toBeEnabled();
  });

  it('opens ExtensionSettingsModal and preserves [REDACTED] secrets when saving other settings', async () => {
    const user = userEvent.setup();
    const sha = 'c'.repeat(64);
    let savedPayload: unknown = null;

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/extensions/repos') {
        return jsonResponse({ items: [] });
      }
      if (url === '/api/v1/extensions') {
        return jsonResponse({
          items: [
            {
              id: 'ext-settings-1',
              repoId: 'repo-1',
              name: 'Configurable Source',
              version: '1.0.0',
              ecosystem: 'aidoku',
              downloadUrl: 'https://example.org/configurable.aix',
              sha256: sha,
              languages: ['en'],
              contentRating: 'safe',
              settings: {
                apiToken: '[REDACTED]',
                pageLimit: '25',
              },
              status: 'approved',
              installed: true,
            },
          ],
        });
      }
      if (url === '/api/v1/extensions/ext-settings-1/settings' && init?.method === 'PUT') {
        savedPayload = JSON.parse(String(init.body));
        return jsonResponse({
          id: 'ext-settings-1',
          repoId: 'repo-1',
          name: 'Configurable Source',
          version: '1.0.0',
          ecosystem: 'aidoku',
          downloadUrl: 'https://example.org/configurable.aix',
          sha256: sha,
          languages: ['en'],
          contentRating: 'safe',
          settings: {
            apiToken: '[REDACTED]',
            pageLimit: '50',
          },
          status: 'approved',
          installed: true,
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    renderExtensionsView();

    await user.click(await screen.findByRole('button', { name: 'Settings for Configurable Source' }));

    const dialog = screen.getByRole('dialog', { name: 'Settings — Configurable Source' });
    const secretInput = within(dialog).getByLabelText(/apiToken/);
    expect(secretInput).toHaveValue('');
    expect(secretInput).toHaveAttribute('placeholder', 'Stored (leave blank to keep)');

    const pageLimitInput = within(dialog).getByLabelText('pageLimit');
    await user.clear(pageLimitInput);
    await user.type(pageLimitInput, '50');
    await user.click(within(dialog).getByRole('button', { name: 'Save Settings' }));

    await waitFor(() => {
      expect(savedPayload).toEqual({ pageLimit: '50' });
    });
    expect(await screen.findByText('Saved settings for "Configurable Source".')).toBeInTheDocument();
  });

  it('prunes removed uninstalled pending_approval bundles on repo sync while keeping digest_changed bundles and updating cached review count', async () => {
    const user = userEvent.setup();
    const sha = 'd'.repeat(64);
    const prevSha = 'e'.repeat(64);

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/extensions/repos') {
        return jsonResponse({
          items: [
            {
              id: 'repo-1',
              name: 'Manga Repo',
              ecosystem: 'aidoku',
              indexUrl: 'https://example.org/manga/index.json',
              enabled: true,
            },
          ],
        });
      }
      if (url === '/api/v1/extensions') {
        return jsonResponse({
          items: [
            {
              id: 'ext-digest',
              repoId: 'repo-1',
              name: 'Digest Changed Ext',
              version: '1.1.0',
              ecosystem: 'aidoku',
              downloadUrl: 'https://example.org/manga/digest.aix',
              sha256: sha,
              approvedSha256: prevSha,
              languages: ['en'],
              contentRating: 'safe',
              settings: {},
              status: 'digest_changed',
              installed: false,
            },
            {
              id: 'ext-removed',
              repoId: 'repo-1',
              name: 'Removed Pending Ext',
              version: '0.1.0',
              ecosystem: 'aidoku',
              downloadUrl: 'https://example.org/manga/removed.aix',
              sha256: 'f'.repeat(64),
              languages: ['en'],
              contentRating: 'safe',
              settings: {},
              status: 'pending_approval',
              installed: false,
            },
          ],
        });
      }
      if (url === '/api/v1/extensions/repos/repo-1/sync' && init?.method === 'POST') {
        return jsonResponse({
          items: [
            {
              id: 'ext-kept',
              repoId: 'repo-1',
              name: 'Kept Pending Ext',
              version: '0.2.0',
              ecosystem: 'aidoku',
              downloadUrl: 'https://example.org/manga/kept.aix',
              sha256: '1'.repeat(64),
              languages: ['en'],
              contentRating: 'safe',
              settings: {},
              status: 'pending_approval',
              installed: false,
            },
          ],
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    const { queryClient } = renderExtensionsView();

    await screen.findByText('Digest Changed Ext');
    expect(countActionableReviews(queryClient.getQueryData(arrQueryKeys.extensions) ?? [])).toBe(1);

    await user.click(screen.getByRole('button', { name: /Repositories/i }));
    await user.click(await screen.findByRole('button', { name: 'Sync repository Manga Repo' }));

    await waitFor(() => {
      expect(screen.getByText('Digest Changed Ext')).toBeInTheDocument();
      expect(screen.getByText('Kept Pending Ext')).toBeInTheDocument();
      expect(screen.queryByText('Removed Pending Ext')).not.toBeInTheDocument();
    });
    expect(countActionableReviews(queryClient.getQueryData(arrQueryKeys.extensions) ?? [])).toBe(1);
  });
});
