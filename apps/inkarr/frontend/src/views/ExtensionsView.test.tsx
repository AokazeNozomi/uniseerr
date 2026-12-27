import { render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { ExtensionsView } from './ExtensionsView';
import { jsonResponse } from '../test/http_fixtures';

describe('ExtensionsView UnisourceTrustGate', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
  });

  it('adds multi-ecosystem repositories and supports TrustGate review with SHA-256, previous digest, ecosystem, languages, content rating, and expectedSha256 approve without fabricated host/proxy fields', async () => {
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

    render(<ExtensionsView />);

    expect(await screen.findByText('Sample Manga Source')).toBeInTheDocument();
    expect(screen.getByText('Digest Changed')).toBeInTheDocument();
    expect(screen.queryByText(/JP Proxy:/i)).not.toBeInTheDocument();

    // Add a paperback repository
    await user.type(screen.getByPlaceholderText('Repository name'), 'Paperback Index');
    await user.type(
      screen.getByPlaceholderText('https://example.org/extensions/index.json'),
      'https://example.org/paperback/index.json',
    );
    await user.selectOptions(screen.getByLabelText('Repository ecosystem'), 'paperback');
    await user.click(screen.getByRole('button', { name: 'Add Repo' }));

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
    expect(dialog).toBeInTheDocument();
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

  it('removes a deleted repository bundles from the rendered list immediately', async () => {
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

    render(<ExtensionsView />);

    expect(await screen.findByText('First Bundle')).toBeInTheDocument();
    expect(screen.getByText('Second Bundle')).toBeInTheDocument();

    await user.click(screen.getByRole('button', { name: 'Remove repository First Repo' }));

    await waitFor(() => {
      expect(screen.queryByText('First Bundle')).not.toBeInTheDocument();
    });
    expect(screen.queryByText('First Repo')).not.toBeInTheDocument();
    expect(screen.getByText('Second Bundle')).toBeInTheDocument();
    expect(screen.getByText('Second Repo')).toBeInTheDocument();
  });

  it('disables Approve until bundle is installed with a SHA-256 digest and omits host/proxy fields', async () => {
    const user = userEvent.setup();

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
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
      throw new Error(`Unexpected fetch: ${url}`);
    });

    render(<ExtensionsView />);

    expect(await screen.findByText('Uninstalled Source')).toBeInTheDocument();
    expect(screen.queryByText(/allowed hosts?/i)).not.toBeInTheDocument();
    expect(screen.queryByText('JP Proxy: never')).not.toBeInTheDocument();

    await user.click(screen.getByRole('button', { name: 'Review Trust Gate' }));

    const dialog = screen.getByRole('dialog', {
      name: 'UnisourceTrustGate — Uninstalled Source',
    });
    expect(
      within(dialog).getByText('Install the bundle first so its SHA-256 digest can be verified.'),
    ).toBeInTheDocument();
    expect(within(dialog).queryByText('No external hosts declared.')).not.toBeInTheDocument();
    expect(within(dialog).queryByText('JP Proxy: never')).not.toBeInTheDocument();
    expect(within(dialog).getByRole('button', { name: 'Approve' })).toBeDisabled();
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

    render(<ExtensionsView />);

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

  it('displays settings save errors inside ExtensionSettingsModal without duplicating a page banner', async () => {
    const user = userEvent.setup();
    const sha = 'd'.repeat(64);
    const errorMessage = 'Invalid extension setting value.';

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/extensions/repos') {
        return jsonResponse({ items: [] });
      }
      if (url === '/api/v1/extensions') {
        return jsonResponse({
          items: [
            {
              id: 'ext-settings-err',
              repoId: 'repo-1',
              name: 'Failing Source',
              version: '1.0.0',
              ecosystem: 'aidoku',
              downloadUrl: 'https://example.org/failing.aix',
              sha256: sha,
              languages: ['en'],
              contentRating: 'safe',
              settings: {
                endpoint: 'https://old.example.org',
              },
              status: 'approved',
              installed: true,
            },
          ],
        });
      }
      if (url === '/api/v1/extensions/ext-settings-err/settings' && init?.method === 'PUT') {
        return jsonResponse(
          { error: { code: 'bad_request', message: errorMessage } },
          400,
        );
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    render(<ExtensionsView />);

    await user.click(await screen.findByRole('button', { name: 'Settings for Failing Source' }));

    const dialog = screen.getByRole('dialog', { name: 'Settings — Failing Source' });
    const endpointInput = within(dialog).getByLabelText('endpoint');
    await user.clear(endpointInput);
    await user.type(endpointInput, 'not-a-url');
    await user.click(within(dialog).getByRole('button', { name: 'Save Settings' }));

    expect(await within(dialog).findByText(errorMessage)).toBeInTheDocument();
    expect(screen.getAllByText(errorMessage)).toHaveLength(1);
  });
});
