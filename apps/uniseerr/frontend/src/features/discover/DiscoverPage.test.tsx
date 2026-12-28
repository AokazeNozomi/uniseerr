import { QueryClientProvider } from '@tanstack/react-query';
import { render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, Route, Routes } from 'react-router-dom';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { AuthGate } from '../../app/AuthGate';
import { ToastProvider } from '../../core/ui/ToastProvider';
import { createTestQueryClient, makeAuthStatus } from '../../test/renderWithAuth';
import { DiscoverPage } from './DiscoverPage';
import { MediaDetailPage } from './MediaDetailPage';

function renderRoute(
  initialEntry: string,
  {
    role = 'user',
    effectiveAllowAdult = false,
  }: { role?: 'admin' | 'user'; effectiveAllowAdult?: boolean } = {},
) {
  const queryClient = createTestQueryClient();
  const auth = makeAuthStatus({
    role,
    allowAdult: effectiveAllowAdult,
    effectiveAllowAdult,
  });

  return {
    auth,
    ...render(
      <QueryClientProvider client={queryClient}>
        <ToastProvider>
          <MemoryRouter initialEntries={[initialEntry]}>
            <AuthGate>
              <Routes>
                <Route path="/" element={<DiscoverPage />} />
                <Route
                  path="/media/:mediaType/:providerId/:externalId"
                  element={<MediaDetailPage />}
                />
                <Route path="/watch-rules" element={<div>Watch Rules Destination</div>} />
                <Route path="/extensions" element={<div>Extensions Destination</div>} />
              </Routes>
            </AuthGate>
          </MemoryRouter>
        </ToastProvider>
      </QueryClientProvider>,
    ),
  };
}

describe('DiscoverPage & MediaDetailPage', () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  it('enforces AdultPolicy badges, hides redundant provider labels in rails, and shows provider label in search', async () => {
    const authSfw = makeAuthStatus({ role: 'user', allowAdult: false, effectiveAllowAdult: false });
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(authSfw);
      }
      if (url.startsWith('/api/v1/discover/providers')) {
        return Response.json({
          items: [
            {
              id: 'tmdb',
              name: 'TMDB',
              media: ['movie'],
              contentRating: 'safe',
              languages: ['en'],
              rails: [],
              showInDiscover: true,
              isBuiltin: true,
            },
          ],
        });
      }
      if (url.startsWith('/api/v1/discover?')) {
        return Response.json({
          rails: [
            {
              id: 'tmdb:trending',
              title: 'Trending Movies',
              providerId: 'tmdb',
              mediaType: 'movie',
              items: [
                {
                  mediaType: 'movie',
                  providerId: 'tmdb',
                  externalId: '101',
                  title: 'Marked Adult Work',
                  isAdult: true,
                  availabilityStatus: 'none',
                },
              ],
            },
          ],
          hasMoreRails: false,
        });
      }
      if (url.startsWith('/api/v1/search?')) {
        return Response.json({
          items: [
            {
              mediaType: 'manga',
              providerId: 'anilist',
              externalId: '202',
              title: 'Mixed Search Hit',
              availabilityStatus: 'requested',
            },
          ],
          total: 1,
        });
      }
      return Response.json({ ok: true });
    });

    const { unmount } = renderRoute('/', { effectiveAllowAdult: false });
    expect(await screen.findByText('Marked Adult Work')).toBeInTheDocument();
    expect(screen.queryByText('18+')).not.toBeInTheDocument();
    expect(screen.queryByText('tmdb')).not.toBeInTheDocument();
    unmount();

    renderRoute('/?q=mixed&provider=anilist&mediaType=manga');
    expect(await screen.findByText('Mixed Search Hit')).toBeInTheDocument();
    expect(screen.getByText('anilist')).toBeInTheDocument();
    expect(screen.getByRole('link', { name: 'Watch this search' })).toHaveAttribute(
      'href',
      '/watch-rules?query=mixed&providerId=anilist&mediaType=manga',
    );
  });

  it('supports See all rail browse with stripped rail id, Load more pagination, and failedProviders retry chip', async () => {
    const user = userEvent.setup();
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus());
      }
      if (url.startsWith('/api/v1/discover/providers')) {
        return Response.json({
          items: [
            {
              id: 'tmdb',
              name: 'TMDB',
              media: ['movie'],
              contentRating: 'safe',
              languages: ['en'],
              rails: [],
              showInDiscover: true,
              isBuiltin: true,
            },
          ],
        });
      }
      if (url.startsWith('/api/v1/discover?')) {
        if (url.includes('railOffset=6')) {
          return Response.json({
            rails: [
              {
                id: 'tmdb:upcoming',
                title: 'Upcoming Films',
                providerId: 'tmdb',
                mediaType: 'movie',
                items: [
                  {
                    mediaType: 'movie',
                    providerId: 'tmdb',
                    externalId: '2',
                    title: 'Second Batch Movie',
                  },
                ],
              },
            ],
            hasMoreRails: false,
          });
        }
        return Response.json({
          rails: [
            {
              id: 'tmdb:trending',
              title: 'Trending Movies',
              providerId: 'tmdb',
              mediaType: 'movie',
              items: [
                {
                  mediaType: 'movie',
                  providerId: 'tmdb',
                  externalId: '1',
                  title: 'First Batch Movie',
                },
              ],
            },
          ],
          failedProviders: [{ id: 'anilist', message: 'Upstream timeout' }],
          hasMoreRails: true,
        });
      }
      if (url.startsWith('/api/v1/catalog/browse?')) {
        return Response.json({
          items: [
            {
              mediaType: 'movie',
              providerId: 'tmdb',
              externalId: '99',
              title: 'Full Rail Item',
            },
          ],
        });
      }
      return Response.json({ ok: true });
    });

    renderRoute('/');
    expect(await screen.findByText('First Batch Movie')).toBeInTheDocument();
    expect(screen.getByText('anilist')).toBeInTheDocument();
    expect(screen.getByText('Upstream timeout')).toBeInTheDocument();

    await user.click(screen.getByRole('button', { name: 'Load more' }));
    expect(await screen.findByText('Second Batch Movie')).toBeInTheDocument();
    expect(screen.getByText('First Batch Movie')).toBeInTheDocument();

    const seeAllButtons = screen.getAllByRole('button', { name: 'See all' });
    await user.click(seeAllButtons[0]!);
    expect(await screen.findByText('Full Rail Item')).toBeInTheDocument();
    expect(
      fetchMock.mock.calls.some(([url]) =>
        String(url).includes('/api/v1/catalog/browse?page=1&limit=24&mediaType=movie&providerId=tmdb&rail=trending'),
      ),
    ).toBe(true);
  });

  it('points admins to Extensions and shows plain copy to users when Discover is empty', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'admin' }));
      }
      if (url.startsWith('/api/v1/discover/providers')) {
        return Response.json({ items: [] });
      }
      return Response.json({ rails: [], items: [], hasMoreRails: false });
    });

    const { unmount } = renderRoute('/', { role: 'admin' });
    expect(await screen.findByRole('link', { name: 'Manage Extensions' })).toHaveAttribute(
      'href',
      '/extensions',
    );
    unmount();

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'user' }));
      }
      if (url.startsWith('/api/v1/discover/providers')) {
        return Response.json({ items: [] });
      }
      return Response.json({ rails: [], items: [], hasMoreRails: false });
    });

    renderRoute('/', { role: 'user' });
    expect(await screen.findByText('No discovery sources are currently available.')).toBeInTheDocument();
    expect(screen.queryByRole('link', { name: 'Manage Extensions' })).not.toBeInTheDocument();
  });

  it('loads MediaDetailPage hero without eager /releases fetch and hides request note for admins and available items', async () => {
    const user = userEvent.setup();
    let releaseCalls = 0;

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'user', effectiveAllowAdult: true, allowAdult: true }));
      }
      if (url.includes('/releases')) {
        releaseCalls += 1;
        return Response.json({
          releases: [
            { id: 'rel-1', title: 'FLAC Lossless Edition', format: 'FLAC', sizeLabel: '420 MB' },
          ],
        });
      }
      if (url.startsWith('/api/v1/discover/manga/sample/EXT000123')) {
        return Response.json({
          mediaType: 'manga',
          providerId: 'sample',
          externalId: 'EXT000123',
          title: 'Hero Detail Work',
          overview: 'Catalog overview text.',
          isAdult: true,
          availabilityStatus: 'none',
          supportsReleasePicker: true,
          mediaServerLinks: [
            { label: 'Open in Komga', service: 'komga', url: 'https://komga.example.com/series/1' },
          ],
        });
      }
      return Response.json({ ok: true });
    });

    const { unmount } = renderRoute('/media/manga/sample/EXT000123', {
      role: 'user',
      effectiveAllowAdult: true,
    });
    expect(await screen.findByRole('heading', { name: 'Hero Detail Work' })).toBeInTheDocument();
    expect(screen.getByText('18+')).toBeInTheDocument();
    expect(screen.getByRole('link', { name: 'Open in Komga' })).toHaveAttribute(
      'href',
      'https://komga.example.com/series/1',
    );
    expect(releaseCalls).toBe(0);
    expect(screen.getByRole('button', { name: 'Add note' })).toBeInTheDocument();

    await user.click(screen.getByRole('button', { name: 'Releases' }));
    expect(await screen.findByText('FLAC Lossless Edition')).toBeInTheDocument();
    expect(releaseCalls).toBe(1);
    unmount();

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'admin' }));
      }
      return Response.json({
        mediaType: 'movie',
        providerId: 'tmdb',
        externalId: '55',
        title: 'Admin Owned Film',
        availabilityStatus: 'none',
      });
    });

    renderRoute('/media/movie/tmdb/55', { role: 'admin' });
    expect(await screen.findByRole('heading', { name: 'Admin Owned Film' })).toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Add note' })).not.toBeInTheDocument();
    await waitFor(() => expect(releaseCalls).toBe(1));
  });

  it('shows error banner on failed Load more batch and retries the same railOffset instead of skipping rails', async () => {
    const user = userEvent.setup();
    const seenOffsets: number[] = [];
    let failOffsetSix = true;

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus());
      }
      if (url.startsWith('/api/v1/discover/providers')) {
        return Response.json({ items: [] });
      }
      if (url.startsWith('/api/v1/discover?')) {
        const parsed = new URL(url, 'http://localhost');
        const offset = Number(parsed.searchParams.get('railOffset') ?? '0');
        seenOffsets.push(offset);
        if (offset === 6 && failOffsetSix) {
          return Response.json(
            { error: { code: 'upstream_error', message: 'Batch 2 failed' } },
            { status: 502 },
          );
        }
        return Response.json({
          rails: [
            {
              id: offset === 0 ? 'ext:batch1' : 'ext:batch2',
              title: offset === 0 ? 'Batch 1 Rail' : 'Batch 2 Rail',
              providerId: 'ext',
              mediaType: 'movie',
              items: [
                {
                  mediaType: 'movie',
                  providerId: 'ext',
                  externalId: offset === 0 ? '1' : '2',
                  title: offset === 0 ? 'First Item' : 'Second Item',
                  availabilityStatus: 'none',
                },
              ],
            },
          ],
          hasMoreRails: offset === 0,
        });
      }
      return Response.json({ ok: true });
    });

    renderRoute('/');
    expect(await screen.findByText('Batch 1 Rail')).toBeInTheDocument();

    await user.click(screen.getByRole('button', { name: 'Load more' }));
    expect(await screen.findByText('Batch 2 failed')).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Retry loading more' })).toBeInTheDocument();

    failOffsetSix = false;
    await user.click(screen.getByRole('button', { name: 'Retry loading more' }));
    expect(await screen.findByText('Batch 2 Rail')).toBeInTheDocument();
    expect(seenOffsets).toEqual([0, 6, 6]);

    // Switching media filter while railOffset === 6 must NOT fire a stale movie&railOffset=6 request.
    const filterUrls: string[] = [];
    const origFetch = globalThis.fetch;
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      filterUrls.push(String(input));
      return origFetch(input, init);
    });
    await user.click(screen.getByRole('tab', { name: 'Movies' }));
    await waitFor(() => {
      expect(
        filterUrls.some((url) => url.includes('mediaType=movie') && url.includes('railOffset=0')),
      ).toBe(true);
    });
    expect(
      filterUrls.some((url) => url.includes('mediaType=movie') && url.includes('railOffset=6')),
    ).toBe(false);
  });

  it('keeps Load more visible when the first rail batch is empty but hasMoreRails is true', async () => {
    const user = userEvent.setup();
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus());
      }
      if (url.startsWith('/api/v1/discover/providers')) {
        return Response.json({ items: [] });
      }
      if (url.startsWith('/api/v1/discover?')) {
        const parsed = new URL(url, 'http://localhost');
        const offset = Number(parsed.searchParams.get('railOffset') ?? '0');
        if (offset === 0) {
          return Response.json({ rails: [], items: [], hasMoreRails: true });
        }
        return Response.json({
          rails: [
            {
              id: 'tmdb:later',
              title: 'Later Batch Rail',
              providerId: 'tmdb',
              items: [
                {
                  mediaType: 'movie',
                  providerId: 'tmdb',
                  externalId: '99',
                  title: 'Later Batch Movie',
                  availabilityStatus: 'none',
                },
              ],
            },
          ],
          hasMoreRails: false,
        });
      }
      return Response.json({ ok: true });
    });

    renderRoute('/');
    expect(
      await screen.findByText('No items in the first rails yet. Load more rails below to keep browsing.'),
    ).toBeInTheDocument();
    expect(screen.queryByText('Nothing to discover yet')).not.toBeInTheDocument();

    await user.click(screen.getByRole('button', { name: 'Load more' }));
    expect(await screen.findByText('Later Batch Movie')).toBeInTheDocument();
  });
});
