import { screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { ArrQueueView } from '@uniseerr/arr-ui';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { jsonResponse } from '../test/http_fixtures';
import { renderWithProviders } from '../test/renderWithProviders';

function renderQueueView() {
  return renderWithProviders(
    <ArrQueueView
      searchPlaceholder="Search by work title, circle, or RJ code…"
      grabLabel="Queue"
    />,
    {
      initialEntries: ['/queue'],
      authStatus: { initialized: true, authenticated: true, username: 'alice' },
    },
  );
}

describe('QueueView (Wave 1 tabs & Prowlarr grab)', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
  });

  it('extracts RJ/BJ/VJ work code as externalId on the Prowlarr Search tab and falls back to release guid', async () => {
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
              title: '[Circle]_[rj01234567] Whispered Rain FLAC',
              sizeBytes: 1024 * 1024 * 250,
              protocol: 'torrent',
              downloadUrl: 'https://example.org/rj.torrent',
            },
            {
              guid: 'guid-no-code',
              indexerId: 9,
              indexerName: 'Test Indexer',
              title: 'Original Voice Pack Volume 1 FLAC',
              sizeBytes: 1024 * 1024 * 120,
              protocol: 'nzb',
              downloadUrl: 'https://example.org/pack.nzb',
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
      'Search by work title, circle, or RJ code…',
    );
    await user.type(searchInput, 'rain');
    await user.click(screen.getByRole('button', { name: 'Search Releases' }));

    const queueButtons = await screen.findAllByRole('button', { name: 'Queue' });
    expect(queueButtons).toHaveLength(2);

    await user.click(queueButtons[0]);
    await user.click(queueButtons[1]);

    await waitFor(() => {
      expect(requestBodies).toHaveLength(2);
    });

    expect(requestBodies[0]).toEqual({
      externalId: 'RJ01234567',
      title: '[Circle]_[rj01234567] Whispered Rain FLAC',
      requestedBy: 'alice',
      sourceUrl: 'https://example.org/rj.torrent',
      releaseOverride: {
        guid: 'guid-rj-release',
        indexerId: 7,
      },
    });

    expect(requestBodies[1]).toEqual({
      externalId: 'guid-no-code',
      title: 'Original Voice Pack Volume 1 FLAC',
      requestedBy: 'alice',
      sourceUrl: 'https://example.org/pack.nzb',
      releaseOverride: {
        guid: 'guid-no-code',
        indexerId: 9,
      },
    });
  });

  it('omits Cancel button on terminal requests in History & Requests and shows it for active ones', async () => {
    const user = userEvent.setup();

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/queue') {
        return jsonResponse({ items: [] });
      }
      if (url === '/api/v1/requests') {
        return jsonResponse({
          items: [
            { remoteRequestId: 'req-completed', libraryExternalId: 'RJ000001', status: 'Completed' },
            { remoteRequestId: 'req-failed', libraryExternalId: 'RJ000002', status: 'failed' },
            { remoteRequestId: 'req-cancelled', libraryExternalId: 'RJ000003', status: 'cancelled' },
            { remoteRequestId: 'req-queued', libraryExternalId: 'RJ000004', status: 'queued' },
            { remoteRequestId: 'req-downloading', libraryExternalId: 'RJ000005', status: 'downloading' },
          ],
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    const { router } = renderQueueView();

    expect(await screen.findByRole('button', { name: 'Cancel request RJ000004' })).toBeEnabled();
    expect(screen.getByRole('button', { name: 'Cancel request RJ000005' })).toBeEnabled();
    expect(screen.queryByRole('button', { name: 'Cancel request RJ000001' })).not.toBeInTheDocument();

    await user.click(screen.getByRole('tab', { name: /History & Requests/i }));
    expect(router.state.location.search).toContain('tab=history');

    expect((await screen.findAllByText('RJ000001')).length).toBeGreaterThanOrEqual(1);
    expect(screen.queryByRole('button', { name: 'Cancel request RJ000001' })).not.toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Cancel request RJ000002' })).not.toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Cancel request RJ000003' })).not.toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Cancel request RJ000004' })).toBeEnabled();
    expect(screen.getByRole('button', { name: 'Cancel request RJ000005' })).toBeEnabled();
  });
});
