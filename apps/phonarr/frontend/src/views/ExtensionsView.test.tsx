import { screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { ArrExtensionsView, arrQueryKeys, countActionableReviews } from '@uniseerr/arr-ui';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { jsonResponse } from '../test/http_fixtures';
import { renderWithProviders } from '../test/renderWithProviders';

function renderExtensionsView() {
  return renderWithProviders(
    <ArrExtensionsView
      runnerName="phonarr-runner"
      trustGateName="TrustGate"
      repoUrlPlaceholder="https://example.org/phonarr-extensions/index.json"
      emptyBundlesMessage={
        <>
          No extension bundles found. Add a repository above to browse available{' '}
          <code className="text-amber-300">.px</code> bundles.
        </>
      }
      awaitingReviewHint="Bundles cannot execute inside phonarr-runner until you verify their SHA-256 digest and allowed hosts."
    />,
    { initialEntries: ['/extensions'] },
  );
}

describe('ExtensionsView (Phonarr vertical slices)', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
    window.localStorage.clear();
  });

  it('defaults to Installed tab, hides raw SHA on table rows, and approves TrustGate expectedSha256', async () => {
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
            {
              id: 'uninstalled-audio',
              repoId: 'repo-1',
              name: 'Uninstalled Audio Source',
              version: '0.5.0',
              downloadUrl: 'https://example.org/extensions/uninstalled.px',
              sha256: 'b'.repeat(64),
              allowedHosts: ['audio.example.org'],
              status: 'pending_approval',
              installed: false,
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

    renderExtensionsView();

    expect(await screen.findByText('Sample Audio Source')).toBeInTheDocument();
    expect(screen.getByRole('tab', { name: /Installed/i })).toHaveAttribute('aria-selected', 'true');
    expect(screen.queryByText('Uninstalled Audio Source')).not.toBeInTheDocument();
    expect(screen.queryByText(sha)).not.toBeInTheDocument();

    await user.click(screen.getByRole('button', { name: /Review Trust Gate/i }));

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

    renderExtensionsView();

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
              id: 'ext-digest',
              repoId: 'repo-1',
              name: 'Digest Changed Ext',
              version: '1.1.0',
              downloadUrl: 'https://example.org/audio/digest.px',
              sha256: sha,
              approvedSha256: prevSha,
              status: 'digest_changed',
              installed: false,
            },
            {
              id: 'ext-removed',
              repoId: 'repo-1',
              name: 'Removed Pending Ext',
              version: '0.1.0',
              downloadUrl: 'https://example.org/audio/removed.px',
              sha256: 'f'.repeat(64),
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
              downloadUrl: 'https://example.org/audio/kept.px',
              sha256: '1'.repeat(64),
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
    await user.click(await screen.findByRole('button', { name: 'Sync repository Audio Repo' }));

    await waitFor(() => {
      expect(screen.getByText('Digest Changed Ext')).toBeInTheDocument();
      expect(screen.getByText('Kept Pending Ext')).toBeInTheDocument();
      expect(screen.queryByText('Removed Pending Ext')).not.toBeInTheDocument();
    });
    expect(countActionableReviews(queryClient.getQueryData(arrQueryKeys.extensions) ?? [])).toBe(1);
  });
});
