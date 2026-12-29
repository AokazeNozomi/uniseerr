import { screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { ArrQueueView } from '@uniseerr/arr-ui';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { jsonResponse } from '../test/http_fixtures';
import { renderWithProviders } from '../test/renderWithProviders';

function renderQueueView() {
  return renderWithProviders(
    <ArrQueueView
      searchPlaceholder="Search by manga title, author, volume, or RJ code…"
      grabLabel="Grab"
    />,
    {
      initialEntries: ['/queue'],
      authStatus: { initialized: true, authenticated: true, username: 'alice' },
    },
  );
}

describe('QueueView Prowlarr grab and cancellation', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
  });

  it('switches to URL-synced Prowlarr Search tab, extracts RJ/BJ/VJ work code as externalId, and falls back to release guid otherwise', async () => {
    const user = userEvent.setup();
    const requestBodies: Array<Record<string, unknown>> = [];

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/queue') {
        return jsonResponse({ items: [] });
      }
      if (url === '/api/v1/requests' && (!init?.method || init.method === 'GET')) {
        return jsonResponse({ items: [] });
      }
      if (url.startsWith('/api/v1/releases/search?')) {
        return jsonResponse({
          items: [
            {
              guid: 'guid-rj-release',
              indexerId: 7,
              indexerName: 'Test Indexer',
              title: '[Circle]_[rj01234567] Sample Doujinshi CBZ',
              sizeBytes: 1024 * 1024 * 90,
              protocol: 'torrent',
              downloadUrl: 'https://example.org/rj.torrent',
            },
            {
              guid: 'guid-no-code',
              indexerId: 9,
              indexerName: 'Test Indexer',
              title: 'Original Manga Volume 01 CBZ',
              sizeBytes: 1024 * 1024 * 120,
              protocol: 'nzb',
              downloadUrl: 'https://example.org/vol1.nzb',
            },
          ],
        });
      }
      if (url === '/api/v1/requests' && init?.method === 'POST') {
        const body = JSON.parse(String(init.body)) as Record<string, unknown>;
        requestBodies.push(body);
        return jsonResponse({
          remoteRequestId: `req-${requestBodies.length}`,
          status: 'queued',
          libraryExternalId: body.externalId,
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    const { router } = renderQueueView();

    await user.click(await screen.findByRole('tab', { name: 'Prowlarr Search' }));
    expect(router.state.location.search).toContain('tab=search');

    const searchInput = await screen.findByPlaceholderText(
      'Search by manga title, author, volume, or RJ code…',
    );
    await user.type(searchInput, 'sample');
    await user.click(screen.getByRole('button', { name: 'Search Releases' }));

    const grabButtons = await screen.findAllByRole('button', { name: 'Grab' });
    expect(grabButtons).toHaveLength(2);

    await user.click(grabButtons[0]);
    await user.click(grabButtons[1]);

    await waitFor(() => {
      expect(requestBodies).toHaveLength(2);
    });

    expect(requestBodies[0]).toEqual({
      externalId: 'guid-no-code',
      title: 'Original Manga Volume 01 CBZ',
      requestedBy: 'alice',
      sourceUrl: 'https://example.org/vol1.nzb',
      releaseOverride: {
        guid: 'guid-no-code',
        indexerId: 9,
      },
    });

    expect(requestBodies[1]).toEqual({
      externalId: 'RJ01234567',
      title: '[Circle]_[rj01234567] Sample Doujinshi CBZ',
      requestedBy: 'alice',
      sourceUrl: 'https://example.org/rj.torrent',
      releaseOverride: {
        guid: 'guid-rj-release',
        indexerId: 7,
      },
    });
  });

  it('omits Cancel buttons on terminal requests in History & Requests tab and shows them on active requests', async () => {
    const user = userEvent.setup();
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/queue') {
        return jsonResponse({ items: [] });
      }
      if (url === '/api/v1/requests') {
        return jsonResponse({
          items: [
            { remoteRequestId: 'req-completed', libraryExternalId: 'MANGA-01', status: 'Completed' },
            { remoteRequestId: 'req-failed', libraryExternalId: 'MANGA-02', status: 'failed' },
            { remoteRequestId: 'req-cancelled', libraryExternalId: 'MANGA-03', status: 'cancelled' },
            { remoteRequestId: 'req-queued', libraryExternalId: 'MANGA-04', status: 'queued' },
            { remoteRequestId: 'req-downloading', libraryExternalId: 'MANGA-05', status: 'downloading' },
          ],
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    const { router } = renderQueueView();

    expect(await screen.findByRole('button', { name: 'Cancel request MANGA-04' })).toBeEnabled();
    expect(screen.getByRole('button', { name: 'Cancel request MANGA-05' })).toBeEnabled();
    expect(screen.queryByText('MANGA-01')).not.toBeInTheDocument();

    await user.click(screen.getByRole('tab', { name: /History & Requests/i }));
    expect(router.state.location.search).toContain('tab=history');

    expect((await screen.findAllByText('MANGA-01')).length).toBeGreaterThanOrEqual(1);
    expect(screen.getAllByText('MANGA-02').length).toBeGreaterThanOrEqual(1);
    expect(screen.getAllByText('MANGA-03').length).toBeGreaterThanOrEqual(1);

    expect(screen.queryByRole('button', { name: 'Cancel request MANGA-01' })).not.toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Cancel request MANGA-02' })).not.toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Cancel request MANGA-03' })).not.toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Cancel request MANGA-04' })).toBeEnabled();
    expect(screen.getByRole('button', { name: 'Cancel request MANGA-05' })).toBeEnabled();
  });
});
