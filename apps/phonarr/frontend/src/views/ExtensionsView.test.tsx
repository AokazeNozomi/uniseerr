import { render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { jsonResponse } from '../test/http_fixtures';
import { ExtensionsView } from './ExtensionsView';

describe('ExtensionsView Trust Gate', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
  });

  it('displays SHA-256 digest, allowedHosts, jpProxyPolicy, and supports Approve', async () => {
    const user = userEvent.setup();
    const sha = 'a1b2c3d4e5f60718293a4b5c6d7e8f90123456789abcdef0123456789abcdef0';
    const prevSha = '0000000000000000000000000000000000000000000000000000000000001111';

    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/extensions/repos') {
        return jsonResponse({
          items: [
            {
              id: 'repo-1',
              name: 'Community Audio Index',
              indexUrl: 'https://example.org/extensions/index.json',
              enabled: true,
              createdAt: '2026-12-01T00:00:00Z',
            },
          ],
        });
      }
      if (url === '/api/v1/extensions') {
        return jsonResponse({
          items: [
            {
              id: 'sample-audio',
              repoId: 'repo-1',
              name: 'Sample Audio Source',
              version: '1.2.0',
              downloadUrl: 'https://example.org/extensions/sample-audio.px',
              sha256: sha,
              approvedSha256: prevSha,
              allowedHosts: ['audio.example.org', 'cdn.example.org'],
              jpProxyPolicy: 'fallback_403_451',
              contentRating: 'safe',
              capabilities: ['browse', 'search'],
              settings: {},
              status: 'digest_changed',
              installed: true,
              updatedAt: '2026-12-02T00:00:00Z',
            },
          ],
        });
      }
      if (url === '/api/v1/extensions/sample-audio/approve' && init?.method === 'POST') {
        return jsonResponse({
          id: 'sample-audio',
          repoId: 'repo-1',
          name: 'Sample Audio Source',
          version: '1.2.0',
          downloadUrl: 'https://example.org/extensions/sample-audio.px',
          sha256: sha,
          approvedSha256: sha,
          allowedHosts: ['audio.example.org', 'cdn.example.org'],
          jpProxyPolicy: 'fallback_403_451',
          contentRating: 'safe',
          capabilities: ['browse', 'search'],
          settings: {},
          status: 'approved',
          installed: true,
          updatedAt: '2026-12-03T00:00:00Z',
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    render(<ExtensionsView />);

    expect(await screen.findByText('Sample Audio Source')).toBeInTheDocument();
    expect(screen.getByText('Digest Changed')).toBeInTheDocument();

    await user.click(screen.getByRole('button', { name: 'Review Trust Gate' }));

    expect(
      screen.getByRole('dialog', { name: 'TrustGate — Sample Audio Source' }),
    ).toBeInTheDocument();
    expect(screen.getByText(sha)).toBeInTheDocument();
    expect(screen.getByText(prevSha)).toBeInTheDocument();
    expect(screen.getByText('audio.example.org')).toBeInTheDocument();
    expect(screen.getByText('cdn.example.org')).toBeInTheDocument();
    expect(screen.getByText('fallback_403_451')).toBeInTheDocument();

    await user.click(screen.getByRole('button', { name: 'Approve' }));

    await waitFor(() => {
      expect(fetchMock).toHaveBeenCalledWith(
        '/api/v1/extensions/sample-audio/approve',
        expect.objectContaining({
          method: 'POST',
          body: JSON.stringify({ expectedSha256: sha }),
        }),
      );
    });
    const approveCall = fetchMock.mock.calls.find(
      ([url]) => url === '/api/v1/extensions/sample-audio/approve',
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
              enabled: true,
            },
            {
              id: 'repo-2',
              name: 'Second Repo',
              indexUrl: 'https://example.org/second/index.json',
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
              downloadUrl: 'https://example.org/first/bundle.px',
              sha256: sha,
              allowedHosts: ['first.example.org'],
              jpProxyPolicy: 'never',
              status: 'pending_approval',
              installed: false,
            },
            {
              id: 'bundle-2',
              repoId: 'repo-2',
              name: 'Second Bundle',
              version: '2.0.0',
              downloadUrl: 'https://example.org/second/bundle.px',
              sha256: sha,
              allowedHosts: ['second.example.org'],
              jpProxyPolicy: 'never',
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

  it('disables Approve until a .px bundle is installed with a SHA-256 digest', async () => {
    const user = userEvent.setup();

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/extensions/repos') {
        return jsonResponse({
          items: [
            {
              id: 'repo-1',
              name: 'Audio Repo',
              indexUrl: 'https://example.org/audio/index.json',
              enabled: true,
            },
          ],
        });
      }
      if (url === '/api/v1/extensions') {
        return jsonResponse({
          items: [
            {
              id: 'uninstalled-px',
              repoId: 'repo-1',
              name: 'Uninstalled Audio Source',
              version: '1.0.0',
              downloadUrl: 'https://example.org/audio/source.px',
              sha256: '',
              allowedHosts: ['audio.example.org'],
              jpProxyPolicy: 'never',
              status: 'pending_approval',
              installed: false,
            },
          ],
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    render(<ExtensionsView />);

    expect(await screen.findByText('Uninstalled Audio Source')).toBeInTheDocument();
    await user.click(screen.getByRole('button', { name: 'Review Trust Gate' }));

    const dialog = screen.getByRole('dialog', {
      name: 'TrustGate — Uninstalled Audio Source',
    });
    expect(dialog).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Approve' })).toBeDisabled();
  });

  it('opens ExtensionSettingsModal, preserves [REDACTED] secrets on save, and renders save errors inside the modal only', async () => {
    const user = userEvent.setup();
    const sha = 'c'.repeat(64);
    let saveAttempts = 0;

    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/extensions/repos') {
        return jsonResponse({
          items: [
            {
              id: 'repo-1',
              name: 'Audio Repo',
              indexUrl: 'https://example.org/audio/index.json',
              enabled: true,
            },
          ],
        });
      }
      if (url === '/api/v1/extensions') {
        return jsonResponse({
          items: [
            {
              id: 'sample-audio',
              repoId: 'repo-1',
              name: 'Sample Audio Source',
              version: '1.0.0',
              downloadUrl: 'https://example.org/audio/source.px',
              sha256: sha,
              approvedSha256: sha,
              allowedHosts: ['audio.example.org'],
              jpProxyPolicy: 'fallback_403_451',
              status: 'approved',
              installed: true,
              settings: {
                locale: 'ja-JP',
                apiToken: '[REDACTED]',
              },
            },
          ],
        });
      }
      if (url === '/api/v1/extensions/sample-audio/settings' && init?.method === 'PUT') {
        saveAttempts += 1;
        if (saveAttempts === 1) {
          return jsonResponse({ error: 'Upstream rejected settings.' }, 500);
        }
        return jsonResponse({
          id: 'sample-audio',
          repoId: 'repo-1',
          name: 'Sample Audio Source',
          version: '1.0.0',
          downloadUrl: 'https://example.org/audio/source.px',
          sha256: sha,
          approvedSha256: sha,
          allowedHosts: ['audio.example.org'],
          jpProxyPolicy: 'fallback_403_451',
          status: 'approved',
          installed: true,
          settings: {
            locale: 'en-US',
            apiToken: '[REDACTED]',
          },
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    render(<ExtensionsView />);

    expect(await screen.findByText('Sample Audio Source')).toBeInTheDocument();
    expect(screen.getByText('1 allowed host')).toBeInTheDocument();
    expect(screen.getByText('JP Proxy: fallback_403_451')).toBeInTheDocument();

    await user.click(screen.getByRole('button', { name: 'Settings for Sample Audio Source' }));
    const dialog = screen.getByRole('dialog', { name: 'Settings — Sample Audio Source' });
    expect(dialog).toBeInTheDocument();
    expect(screen.getByText('Stored')).toBeInTheDocument();

    const localeInput = screen.getByLabelText('locale');
    await user.clear(localeInput);
    await user.type(localeInput, 'en-US');
    await user.click(screen.getByRole('button', { name: 'Save Settings' }));

    expect(await screen.findAllByText('Upstream rejected settings.')).toHaveLength(1);
    expect(dialog).toContainElement(screen.getByText('Upstream rejected settings.'));

    await user.click(screen.getByRole('button', { name: 'Save Settings' }));

    await waitFor(() => {
      expect(
        screen.queryByRole('dialog', { name: 'Settings — Sample Audio Source' }),
      ).not.toBeInTheDocument();
    });

    const putCalls = fetchMock.mock.calls.filter(
      ([url, init]) =>
        url === '/api/v1/extensions/sample-audio/settings' && init?.method === 'PUT',
    );
    expect(putCalls).toHaveLength(2);
    expect(JSON.parse(String(putCalls[1]?.[1]?.body))).toEqual({ locale: 'en-US' });
    expect(await screen.findByText('Saved settings for "Sample Audio Source".')).toBeInTheDocument();
  });
});
