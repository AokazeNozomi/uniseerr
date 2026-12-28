import { render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { jsonResponse } from '../test/http_fixtures';
import { ExtensionsView } from './ExtensionsView';

describe('ExtensionsView (Phonarr vertical slices)', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
  });

  it('reviews TrustGate fields and submits expectedSha256 approve contract', async () => {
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
    await user.click(screen.getByRole('button', { name: 'Review Trust Gate' }));

    expect(
      screen.getByRole('dialog', { name: 'TrustGate — Sample Audio Source' }),
    ).toBeInTheDocument();
    expect(screen.getByText(sha)).toBeInTheDocument();
    expect(screen.getByText(prevSha)).toBeInTheDocument();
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
    expect(new Headers(approveCall?.[1]?.headers).get('Content-Type')).toBe('application/json');
    expect(await screen.findByText('Approved')).toBeInTheDocument();
  });

  it('omits unchanged [REDACTED] secrets when saving extension settings over fetch', async () => {
    const user = userEvent.setup();
    const sha = 'c'.repeat(64);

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

    await user.click(await screen.findByRole('button', { name: 'Settings for Sample Audio Source' }));
    const localeInput = screen.getByLabelText('locale');
    await user.clear(localeInput);
    await user.type(localeInput, 'en-US');
    await user.click(screen.getByRole('button', { name: 'Save Settings' }));

    await waitFor(() => {
      expect(
        screen.queryByRole('dialog', { name: 'Settings — Sample Audio Source' }),
      ).not.toBeInTheDocument();
    });

    const putCall = fetchMock.mock.calls.find(
      ([url, init]) =>
        url === '/api/v1/extensions/sample-audio/settings' && init?.method === 'PUT',
    );
    expect(putCall).toBeDefined();
    expect(JSON.parse(String(putCall?.[1]?.body))).toEqual({ locale: 'en-US' });
  });
});
