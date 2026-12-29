import { ToastProvider } from '@uniseerr/arr-ui/primitives';
import { QueryClientProvider } from '@tanstack/react-query';
import { render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { Link, MemoryRouter, Route, Routes } from 'react-router-dom';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { AuthGate } from '../../app/AuthGate';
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
    queryClient,
    ...render(
      <QueryClientProvider client={queryClient}>
        <ToastProvider>
          <MemoryRouter initialEntries={[initialEntry]}>
            <AuthGate>
              <Routes>
                <Route path="/" element={<DiscoverPage />} />
                <Route
                  path="/media/:mediaType/:providerId/:externalId"
                  element={
                    <>
                      <MediaDetailPage />
                      <Link to="/media/audio/sample/NEXT999">Next Item</Link>
                    </>
                  }
                />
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
    expect(screen.queryByRole('link', { name: 'Watch this search' })).not.toBeInTheDocument();
  });

  it('builds category tabs dynamically from enabled extensions media arrays', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus());
      }
      if (url.startsWith('/api/v1/discover/providers')) {
        return Response.json({
          items: [
            {
              id: 'sample-audio',
              name: 'Sample Audio',
              media: ['audio', 'manga'],
              contentRating: 'safe',
              languages: ['en'],
              rails: [],
              showInDiscover: true,
              isBuiltin: false,
            },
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
      return Response.json({ rails: [], items: [], hasMoreRails: false });
    });

    renderRoute('/');
    await screen.findByRole('tab', { name: 'Audio' });
    const tabs = screen.getAllByRole('tab');
    expect(tabs.map((tab) => tab.textContent?.trim())).toEqual(['All', 'Audio', 'Manga', 'Movies']);
    expect(screen.queryByRole('tab', { name: 'TV' })).not.toBeInTheDocument();
    expect(screen.queryByRole('tab', { name: 'Anime' })).not.toBeInTheDocument();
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

  it('loads MediaDetailPage without /releases, submits sourceUrl and translate, and resets translate on submit and item change', async () => {
    const user = userEvent.setup();
    const requestBodies: Record<string, unknown>[] = [];
    const seenUrls: string[] = [];

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      seenUrls.push(url);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'user', effectiveAllowAdult: true, allowAdult: true }));
      }
      if (url.endsWith('/api/v1/requests') && init?.method === 'POST') {
        requestBodies.push(JSON.parse(String(init.body)) as Record<string, unknown>);
        return Response.json({ id: `req-${requestBodies.length}`, status: 'pending' }, { status: 201 });
      }
      if (url.startsWith('/api/v1/discover/manga/sample/EXT000123')) {
        return Response.json({
          mediaType: 'manga',
          providerId: 'sample',
          externalId: 'EXT000123',
          title: 'Hero Detail Work',
          overview: 'Catalog overview text.',
          canonicalUrl: 'https://catalog.example.com/work/EXT000123',
          isAdult: true,
          availabilityStatus: 'none',
          mediaServerLinks: [
            { label: 'Open in Komga', service: 'komga', url: 'https://komga.example.com/series/1' },
          ],
        });
      }
      if (url.startsWith('/api/v1/discover/audio/sample/NEXT999')) {
        return Response.json({
          mediaType: 'audio',
          providerId: 'sample',
          externalId: 'NEXT999',
          title: 'Next Audio Work',
          canonicalUrl: 'https://catalog.example.com/work/NEXT999',
          availabilityStatus: 'none',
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
    expect(screen.queryByRole('button', { name: 'Releases' })).not.toBeInTheDocument();
    expect(seenUrls.some((url) => url.includes('/releases'))).toBe(false);
    expect(screen.getByRole('button', { name: 'Add note' })).toBeInTheDocument();

    const translateCheckbox = screen.getByRole('checkbox', {
      name: 'Needs translation (KeigoSub)',
    });
    expect(translateCheckbox).not.toBeChecked();

    await user.click(translateCheckbox);
    expect(translateCheckbox).toBeChecked();

    // Navigating to a different item resets the checkbox to false.
    await user.click(screen.getByRole('link', { name: 'Next Item' }));
    expect(await screen.findByRole('heading', { name: 'Next Audio Work' })).toBeInTheDocument();
    const nextTranslateCheckbox = screen.getByRole('checkbox', {
      name: 'Needs translation (KeigoSub)',
    });
    expect(nextTranslateCheckbox).not.toBeChecked();

    // Submitting with translate checked sends sourceUrl + translate: true and resets checkbox.
    await user.click(nextTranslateCheckbox);
    await user.click(screen.getByRole('button', { name: 'Request' }));
    await waitFor(() => expect(requestBodies).toHaveLength(1));
    expect(requestBodies[0]).toMatchObject({
      mediaType: 'audio',
      providerId: 'sample',
      externalId: 'NEXT999',
      sourceUrl: 'https://catalog.example.com/work/NEXT999',
      translate: true,
    });
    expect(requestBodies[0]).not.toHaveProperty('releaseId');
    expect(requestBodies[0]).not.toHaveProperty('targetInstanceId');
    expect(requestBodies[0]).not.toHaveProperty('releaseOverride');
    await waitFor(() => expect(nextTranslateCheckbox).not.toBeChecked());
    unmount();

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'admin' }));
      }
      if (url.endsWith('/api/v1/requests') && init?.method === 'POST') {
        requestBodies.push(JSON.parse(String(init.body)) as Record<string, unknown>);
        return Response.json({ id: 'req-admin', status: 'approved' }, { status: 201 });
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
    expect(screen.getByRole('checkbox', { name: 'Needs translation (KeigoSub)' })).not.toBeChecked();
    await user.click(screen.getByRole('button', { name: 'Request' }));
    await waitFor(() => expect(requestBodies).toHaveLength(2));
    expect(requestBodies[1]).toMatchObject({
      mediaType: 'movie',
      providerId: 'tmdb',
      externalId: '55',
      translate: false,
    });
    expect(requestBodies[1]).not.toHaveProperty('sourceUrl');
    expect(seenUrls.some((url) => url.includes('/releases'))).toBe(false);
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
        return Response.json({
          items: [
            {
              id: 'ext',
              name: 'Ext',
              media: ['movie'],
              contentRating: 'safe',
              languages: ['en'],
              rails: [],
              showInDiscover: true,
              isBuiltin: false,
            },
          ],
        });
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

  it('recovers from stale ?mediaType= query param once providers finish loading', async () => {
    const discoverUrls: string[] = [];
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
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
              media: ['movie', 'tv'],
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
        discoverUrls.push(url);
        const parsed = new URL(url, 'http://localhost');
        if (parsed.searchParams.get('mediaType') === 'anime') {
          return Response.json({ rails: [], items: [], hasMoreRails: false });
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
                  externalId: '501',
                  title: 'Recovered Rail Movie',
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

    renderRoute('/?mediaType=anime');
    expect(await screen.findByText('Recovered Rail Movie')).toBeInTheDocument();
    expect(screen.queryByText('Nothing to discover yet')).not.toBeInTheDocument();
    expect(screen.getByRole('tab', { name: 'All' })).toHaveAttribute('aria-selected', 'true');
    expect(screen.queryByRole('tab', { name: 'Anime' })).not.toBeInTheDocument();
    expect(
      discoverUrls.some((url) => new URL(url, 'http://localhost').searchParams.get('mediaType') === 'all'),
    ).toBe(true);
  });

  it('shows Request 4K when has4k is true and restricts Advanced Options to admins', async () => {
    const user = userEvent.setup();
    const requestBodies: Record<string, unknown>[] = [];
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'user' }));
      }
      if (url.startsWith('/api/v1/requests/options?')) {
        return Response.json({
          has4k: true,
          items: [
            { id: 'radarr-1', name: 'Radarr HD', kind: 'radarr', isDefault: true, is4k: false, isAdult: false },
            { id: 'radarr-4k', name: 'Radarr 4K', kind: 'radarr', isDefault: false, is4k: true, isAdult: false },
          ],
        });
      }
      if (url.endsWith('/api/v1/requests') && init?.method === 'POST') {
        requestBodies.push(JSON.parse(String(init.body)) as Record<string, unknown>);
        return Response.json({ id: 'req-4k', status: 'pending' }, { status: 201 });
      }
      return Response.json({
        mediaType: 'movie',
        providerId: 'tmdb',
        externalId: '777',
        title: 'Four Kay Movie',
        availabilityStatus: 'none',
      });
    });

    const { unmount } = renderRoute('/media/movie/tmdb/777', { role: 'user' });
    expect(await screen.findByRole('button', { name: 'Request 4K' })).toBeVisible();
    expect(screen.queryByRole('button', { name: 'Advanced Options' })).not.toBeInTheDocument();
    await user.click(screen.getByRole('button', { name: 'Request 4K' }));
    await waitFor(() => expect(requestBodies).toHaveLength(1));
    expect(requestBodies[0]).toMatchObject({ is4k: true });
    unmount();

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'admin' }));
      }
      if (url.startsWith('/api/v1/requests/options?')) {
        return Response.json({
          has4k: true,
          items: [
            {
              id: 'radarr-1',
              name: 'Radarr HD',
              kind: 'radarr',
              isDefault: true,
              is4k: false,
              isAdult: false,
              defaultRootFolder: '/movies',
              defaultQualityProfileId: 1,
            },
            {
              id: 'radarr-4k',
              name: 'Radarr 4K',
              kind: 'radarr',
              isDefault: false,
              is4k: true,
              isAdult: false,
              defaultRootFolder: '/movies/4k',
              defaultQualityProfileId: 5,
            },
          ],
        });
      }
      if (url.endsWith('/api/v1/requests') && init?.method === 'POST') {
        requestBodies.push(JSON.parse(String(init.body)) as Record<string, unknown>);
        return Response.json({ id: 'req-admin-adv', status: 'queued' }, { status: 201 });
      }
      return Response.json({
        mediaType: 'movie',
        providerId: 'tmdb',
        externalId: '777',
        title: 'Four Kay Movie',
        availabilityStatus: 'none',
      });
    });

    renderRoute('/media/movie/tmdb/777', { role: 'admin' });
    await user.click(await screen.findByRole('button', { name: 'Advanced Options' }));
    await user.selectOptions(screen.getByLabelText('Target Instance'), 'radarr-1');
    await user.type(screen.getByLabelText('Root Folder Override'), '/movies/custom');
    await user.type(screen.getByLabelText('Quality Profile ID'), '5');
    await user.type(screen.getByLabelText('Tags'), 'vip, remux');
    await user.click(screen.getByRole('button', { name: 'Request' }));
    await waitFor(() => expect(requestBodies).toHaveLength(2));
    expect(requestBodies[1]).toMatchObject({
      targetInstanceId: 'radarr-1',
      rootFolderPath: '/movies/custom',
      qualityProfileId: 5,
      tags: ['vip', 'remux'],
      is4k: false,
    });
  });

  it('shows Partial badge, season checklist, keeps Request enabled on partially_available, and forwards externalIds + seasons + monitorType', async () => {
    const user = userEvent.setup();
    const requestBodies: Record<string, unknown>[] = [];
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'user' }));
      }
      if (url.startsWith('/api/v1/requests/options?')) {
        return Response.json({ has4k: false, items: [] });
      }
      if (url.endsWith('/api/v1/requests') && init?.method === 'POST') {
        requestBodies.push(JSON.parse(String(init.body)) as Record<string, unknown>);
        return Response.json({ id: 'req-s2', status: 'pending' }, { status: 201 });
      }
      return Response.json({
        mediaType: 'tv',
        providerId: 'tmdb',
        externalId: '1396',
        title: 'Multi-Season Series',
        availabilityStatus: 'partially_available',
        externalIds: { tmdbId: 1396, tvdbId: 81189 },
        seasons: [
          {
            seasonNumber: 0,
            name: 'Specials',
            episodeCount: 2,
            availabilityStatus: 'none',
          },
          {
            seasonNumber: 1,
            name: 'Season 1',
            episodeCount: 10,
            availabilityStatus: 'available',
          },
          {
            seasonNumber: 2,
            name: 'Season 2',
            episodeCount: 12,
            availabilityStatus: 'none',
          },
        ],
      });
    });

    renderRoute('/media/tv/tmdb/1396', { role: 'user' });
    expect(await screen.findByText('Partial')).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Request' })).toBeEnabled();

    const specialsBox = screen.getByRole('checkbox', { name: /Specials/i });
    const season1Box = screen.getByRole('checkbox', { name: /Season 1/i });
    const season2Box = screen.getByRole('checkbox', { name: /Season 2/i });

    expect(specialsBox).not.toBeChecked();
    expect(season1Box).not.toBeChecked();
    expect(season2Box).toBeChecked();

    await user.click(screen.getByRole('button', { name: 'Select all' }));
    expect(specialsBox).not.toBeChecked();
    expect(season1Box).toBeChecked();
    expect(season2Box).toBeChecked();

    await user.click(screen.getByRole('button', { name: 'Select missing' }));
    expect(specialsBox).not.toBeChecked();
    expect(season1Box).not.toBeChecked();
    expect(season2Box).toBeChecked();

    await user.click(screen.getByRole('button', { name: 'Request' }));
    await waitFor(() => expect(requestBodies).toHaveLength(1));
    expect(requestBodies[0]).toMatchObject({
      mediaType: 'tv',
      providerId: 'tmdb',
      externalId: '1396',
      externalIds: { tmdbId: 1396, tvdbId: 81189 },
      monitorType: 'specific_seasons',
      seasons: [2],
    });
  });

  it('shows Request Translation (KeigoSub) on available titles and supports admin Request on behalf of dropdown', async () => {
    const user = userEvent.setup();
    const translateBodies: Record<string, unknown>[] = [];
    const requestBodies: Record<string, unknown>[] = [];

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'admin' }));
      }
      if (url.endsWith('/api/v1/requests/translate') && init?.method === 'POST') {
        translateBodies.push(JSON.parse(String(init.body)) as Record<string, unknown>);
        return Response.json({ id: 'req-tr-1', status: 'available', translate: true }, { status: 201 });
      }
      return Response.json({
        mediaType: 'movie',
        providerId: 'tmdb',
        externalId: '888',
        title: 'Already Available Movie',
        canonicalUrl: 'https://catalog.example.com/movie/888',
        isAdult: false,
        externalIds: { tmdbId: 888 },
        availabilityStatus: 'available',
      });
    });

    const { unmount } = renderRoute('/media/movie/tmdb/888', { role: 'admin' });
    const translateButton = await screen.findByRole('button', {
      name: 'Request Translation (KeigoSub)',
    });
    await user.click(translateButton);
    await waitFor(() => expect(translateBodies).toHaveLength(1));
    expect(translateBodies[0]).toMatchObject({
      mediaType: 'movie',
      providerId: 'tmdb',
      externalId: '888',
      title: 'Already Available Movie',
      isAdult: false,
      sourceUrl: 'https://catalog.example.com/movie/888',
      externalIds: { tmdbId: 888 },
    });
    unmount();

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'admin' }));
      }
      if (url.startsWith('/api/v1/requests/options?')) {
        return Response.json({ has4k: false, items: [] });
      }
      if (url.endsWith('/api/v1/users')) {
        return Response.json({
          items: [
            {
              id: '2',
              username: 'alice',
              displayName: 'Alice',
              role: 'user',
              allowAdult: false,
              autoApprove: false,
              quotaLimit: 5,
              enabled: true,
            },
          ],
        });
      }
      if (url.endsWith('/api/v1/requests') && init?.method === 'POST') {
        requestBodies.push(JSON.parse(String(init.body)) as Record<string, unknown>);
        return Response.json({ id: 'req-behalf', status: 'approved' }, { status: 201 });
      }
      return Response.json({
        mediaType: 'movie',
        providerId: 'tmdb',
        externalId: '889',
        title: 'Admin Behalf Film',
        availabilityStatus: 'none',
      });
    });

    renderRoute('/media/movie/tmdb/889', { role: 'admin' });
    await user.click(await screen.findByRole('button', { name: 'Advanced Options' }));
    const behalfSelect = await screen.findByLabelText('Request on behalf of');
    await waitFor(() => {
      expect(screen.getByRole('option', { name: /Alice/i })).toBeInTheDocument();
    });
    await user.selectOptions(behalfSelect, '2');
    await user.click(screen.getByRole('button', { name: 'Request' }));
    await waitFor(() => expect(requestBodies).toHaveLength(1));
    expect(requestBodies[0]).toMatchObject({
      requestedByUserId: 2,
    });
  });

  it('hides request actions and renders Blocklisted badge for blocklisted titles', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'user' }));
      }
      if (url.startsWith('/api/v1/discover/movie/tmdb/404')) {
        return Response.json({
          mediaType: 'movie',
          providerId: 'tmdb',
          externalId: '404',
          title: 'Blocklisted Film',
          isAdult: false,
          isBlocklisted: true,
          availabilityStatus: 'blocklisted',
        });
      }
      return Response.json({ ok: true });
    });

    renderRoute('/media/movie/tmdb/404', { role: 'user' });
    expect(await screen.findByRole('heading', { name: 'Blocklisted Film' })).toBeInTheDocument();
    expect(screen.getByText('Blocklisted')).toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Request' })).not.toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Request 4K' })).not.toBeInTheDocument();
    expect(screen.queryByRole('checkbox', { name: 'Needs translation (KeigoSub)' })).not.toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Add note' })).not.toBeInTheDocument();
  });

  it('allows admins to Blocklist and Unblock titles from MediaDetailPage', async () => {
    const user = userEvent.setup();
    const blocklistCalls: { method: string; url: string; body?: unknown }[] = [];
    let isBlocklisted = false;

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      const method = init?.method ?? 'GET';
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'admin' }));
      }
      if (url.startsWith('/api/v1/requests/options?')) {
        return Response.json({ has4k: false, items: [] });
      }
      if (url === '/api/v1/blocklist' && method === 'POST') {
        const body = JSON.parse(String(init?.body));
        blocklistCalls.push({ method, url, body });
        isBlocklisted = true;
        return Response.json(
          {
            mediaType: 'movie',
            providerId: 'tmdb',
            externalId: '321',
            title: 'Admin Managed Film',
            isAdult: false,
            createdAt: '2026-12-29T12:00:00Z',
          },
          { status: 201 },
        );
      }
      if (url === '/api/v1/blocklist/movie/tmdb/321' && method === 'DELETE') {
        blocklistCalls.push({ method, url });
        isBlocklisted = false;
        return new Response(null, { status: 204 });
      }
      if (url.startsWith('/api/v1/discover/movie/tmdb/321')) {
        return Response.json({
          mediaType: 'movie',
          providerId: 'tmdb',
          externalId: '321',
          title: 'Admin Managed Film',
          isAdult: false,
          isBlocklisted,
          availabilityStatus: isBlocklisted ? 'blocklisted' : 'none',
        });
      }
      return Response.json({ ok: true });
    });

    const { queryClient } = renderRoute('/media/movie/tmdb/321', { role: 'admin' });
    const invalidateSpy = vi.spyOn(queryClient, 'invalidateQueries');
    await user.click(await screen.findByRole('button', { name: 'Blocklist' }));
    await waitFor(() => expect(blocklistCalls).toHaveLength(1));
    expect(blocklistCalls[0]).toMatchObject({
      method: 'POST',
      url: '/api/v1/blocklist',
      body: {
        mediaType: 'movie',
        providerId: 'tmdb',
        externalId: '321',
        title: 'Admin Managed Film',
        isAdult: false,
      },
    });
    expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ['admin-blocklist'] });

    await user.click(await screen.findByRole('button', { name: 'Unblock' }));
    await waitFor(() => expect(blocklistCalls).toHaveLength(2));
    expect(blocklistCalls[1]).toEqual({
      method: 'DELETE',
      url: '/api/v1/blocklist/movie/tmdb/321',
    });
    expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ['admin-blocklist'] });
  });

  it('opens Report Issue modal on available titles and submits POST /api/v1/issues', async () => {
    const user = userEvent.setup();
    const issueBodies: Record<string, unknown>[] = [];

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'user' }));
      }
      if (url.endsWith('/api/v1/issues') && init?.method === 'POST') {
        issueBodies.push(JSON.parse(String(init.body)) as Record<string, unknown>);
        return Response.json(
          {
            id: 'issue-1',
            mediaType: 'tv',
            providerId: 'tmdb',
            externalId: '654',
            title: 'Playable Show',
            isAdult: false,
            issueType: 'audio',
            status: 'open',
            problemSeason: 2,
            problemEpisode: 4,
            commentCount: 1,
            createdAt: '2026-12-29T12:00:00Z',
            updatedAt: '2026-12-29T12:00:00Z',
          },
          { status: 201 },
        );
      }
      return Response.json({
        mediaType: 'tv',
        providerId: 'tmdb',
        externalId: '654',
        title: 'Playable Show',
        isAdult: false,
        availabilityStatus: 'available',
      });
    });

    renderRoute('/media/tv/tmdb/654', { role: 'user' });
    await user.click(await screen.findByRole('button', { name: 'Report Issue' }));
    expect(screen.getByRole('dialog', { name: 'Report Issue' })).toBeInTheDocument();

    await user.selectOptions(screen.getByLabelText('Issue Type'), 'audio');
    await user.type(screen.getByLabelText('Season (optional)'), '2');
    await user.type(screen.getByLabelText('Episode (optional)'), '4');
    await user.type(screen.getByLabelText('Description'), 'Audio drifts out of sync.');
    await user.click(screen.getByRole('button', { name: 'Submit Issue' }));

    await waitFor(() => expect(issueBodies).toHaveLength(1));
    expect(issueBodies[0]).toEqual({
      mediaType: 'tv',
      providerId: 'tmdb',
      externalId: '654',
      title: 'Playable Show',
      isAdult: false,
      issueType: 'audio',
      problemSeason: 2,
      problemEpisode: 4,
      message: 'Audio drifts out of sync.',
    });
  });

  it('forwards genres and languages on POST /api/v1/requests', async () => {
    const user = userEvent.setup();
    const requestBodies: Record<string, unknown>[] = [];

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'user' }));
      }
      if (url.startsWith('/api/v1/requests/options?')) {
        return Response.json({ has4k: false, items: [] });
      }
      if (url.endsWith('/api/v1/requests') && init?.method === 'POST') {
        requestBodies.push(JSON.parse(String(init.body)) as Record<string, unknown>);
        return Response.json({ id: 'req-meta', status: 'pending' }, { status: 201 });
      }
      return Response.json({
        mediaType: 'movie',
        providerId: 'tmdb',
        externalId: '987',
        title: 'Tagged Film',
        genres: ['Sci-Fi', 'Thriller'],
        language: 'ja',
        availabilityStatus: 'none',
      });
    });

    renderRoute('/media/movie/tmdb/987', { role: 'user' });
    await user.click(await screen.findByRole('button', { name: 'Request' }));
    await waitFor(() => expect(requestBodies).toHaveLength(1));
    expect(requestBodies[0]).toMatchObject({
      genres: ['Sci-Fi', 'Thriller'],
      languages: ['ja'],
    });
  });

  it('disables both Request and Request 4K when specific_seasons has zero selected seasons', async () => {
    const user = userEvent.setup();
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'user' }));
      }
      if (url.startsWith('/api/v1/requests/options?')) {
        return Response.json({ has4k: true, items: [] });
      }
      return Response.json({
        mediaType: 'tv',
        providerId: 'tmdb',
        externalId: '777',
        title: 'Episodic 4K Show',
        availabilityStatus: 'none',
        seasons: [
          { seasonNumber: 1, name: 'Season 1', episodeCount: 10 },
          { seasonNumber: 2, name: 'Season 2', episodeCount: 8 },
        ],
      });
    });

    renderRoute('/media/tv/tmdb/777', { role: 'user' });
    const requestBtn = await screen.findByRole('button', { name: 'Request' });
    const request4kBtn = await screen.findByRole('button', { name: 'Request 4K' });
    expect(requestBtn).toBeEnabled();
    expect(request4kBtn).toBeEnabled();

    await user.selectOptions(screen.getByLabelText('Monitor'), 'specific_seasons');
    const season1Box = screen.getByRole('checkbox', { name: /Season 1/i });
    const season2Box = screen.getByRole('checkbox', { name: /Season 2/i });
    await user.click(season1Box);
    await user.click(season2Box);
    expect(requestBtn).toBeDisabled();
    expect(request4kBtn).toBeDisabled();
  });

  it('guards Back button using history.state.idx > 0 instead of history.length > 1', async () => {
    const user = userEvent.setup();
    const origState = window.history.state;
    window.history.replaceState({ idx: 0 }, '', '/');
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'user' }));
      }
      if (url.startsWith('/api/v1/discover/providers')) {
        return Response.json({ items: [] });
      }
      if (url.startsWith('/api/v1/discover?')) {
        return Response.json({ rails: [], items: [], hasMoreRails: false });
      }
      return Response.json({
        mediaType: 'movie',
        providerId: 'tmdb',
        externalId: '501',
        title: 'Direct Link Film',
        availabilityStatus: 'available',
      });
    });

    try {
      // Simulate window.history.length > 1 with router idx === 0.
      const lengthSpy = vi.spyOn(window.history, 'length', 'get').mockReturnValue(5);
      renderRoute('/media/movie/tmdb/501', { role: 'user' });
      expect(await screen.findByRole('heading', { name: 'Direct Link Film' })).toBeInTheDocument();
      await user.click(screen.getByRole('button', { name: 'Back' }));
      expect(await screen.findByRole('heading', { name: 'Discover' })).toBeInTheDocument();
      lengthSpy.mockRestore();
    } finally {
      window.history.replaceState(origState, '', '/');
    }
  });

  it('hides Season/Episode inputs for non-episodic titles and prevents dismissing Report Issue modal while pending', async () => {
    const user = userEvent.setup();
    let resolveIssue!: (response: Response) => void;

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'user' }));
      }
      if (url.endsWith('/api/v1/issues') && init?.method === 'POST') {
        return new Promise<Response>((resolve) => {
          resolveIssue = resolve;
        });
      }
      return Response.json({
        mediaType: 'movie',
        providerId: 'tmdb',
        externalId: '655',
        title: 'Playable Film',
        isAdult: false,
        availabilityStatus: 'available',
      });
    });

    renderRoute('/media/movie/tmdb/655', { role: 'user' });
    await user.click(await screen.findByRole('button', { name: 'Report Issue' }));
    expect(screen.getByRole('dialog', { name: 'Report Issue' })).toBeInTheDocument();
    expect(screen.queryByLabelText('Season (optional)')).not.toBeInTheDocument();
    expect(screen.queryByLabelText('Episode (optional)')).not.toBeInTheDocument();

    await user.type(screen.getByLabelText('Description'), 'Audio cutout');
    await user.click(screen.getByRole('button', { name: 'Submit Issue' }));

    await user.keyboard('{Escape}');
    expect(screen.getByRole('dialog', { name: 'Report Issue' })).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Close modal' })).toBeDisabled();

    resolveIssue(
      Response.json(
        {
          id: 'issue-2',
          mediaType: 'movie',
          providerId: 'tmdb',
          externalId: '655',
          title: 'Playable Film',
          isAdult: false,
          issueType: 'video',
          status: 'open',
          commentCount: 1,
          createdAt: '2026-12-29T12:00:00Z',
          updatedAt: '2026-12-29T12:00:00Z',
        },
        { status: 201 },
      ),
    );
    await waitFor(() =>
      expect(screen.queryByRole('dialog', { name: 'Report Issue' })).not.toBeInTheDocument(),
    );
  });

  it('refetches all loaded useInfiniteQuery discover rails with updated data', async () => {
    const user = userEvent.setup();
    let generation = 1;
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
                  title: `Batch ${offset === 0 ? 1 : 2} Gen ${generation}`,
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

    const { queryClient } = renderRoute('/');
    expect(await screen.findByText('Batch 1 Gen 1')).toBeInTheDocument();
    await user.click(screen.getByRole('button', { name: 'Load more' }));
    expect(await screen.findByText('Batch 2 Gen 1')).toBeInTheDocument();

    generation = 2;
    await queryClient.refetchQueries({ queryKey: ['discover'] });

    expect(await screen.findByText('Batch 1 Gen 2')).toBeInTheDocument();
    expect(await screen.findByText('Batch 2 Gen 2')).toBeInTheDocument();
    expect(screen.queryByText('Batch 1 Gen 1')).not.toBeInTheDocument();
    expect(screen.queryByText('Batch 2 Gen 1')).not.toBeInTheDocument();
  });

  it('enables Search Next on 20-item pages when hasMore is undefined, respects hasMore false, and keeps Previous on empty page 2', async () => {
    const user = userEvent.setup();
    const twentyItems = Array.from({ length: 20 }, (_, index) => ({
      mediaType: 'movie',
      providerId: 'tmdb',
      externalId: String(index + 1),
      title: `TMDB Result ${index + 1}`,
    }));
    let explicitHasMore: boolean | undefined = undefined;
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus());
      }
      if (url.startsWith('/api/v1/discover/providers')) {
        return Response.json({ items: [] });
      }
      if (url.startsWith('/api/v1/search?')) {
        const page = Number(new URL(url, 'http://localhost').searchParams.get('page') ?? '1');
        if (page === 1) {
          return Response.json({
            items: twentyItems,
            total: 20,
            ...(explicitHasMore !== undefined ? { hasMore: explicitHasMore } : {}),
          });
        }
        return Response.json({ items: [], total: 20, hasMore: false });
      }
      return Response.json({ ok: true });
    });

    const { unmount } = renderRoute('/?q=tmdb');
    expect(await screen.findByText('TMDB Result 1')).toBeInTheDocument();
    const nextButton = screen.getByRole('button', { name: 'Next' });
    expect(nextButton).toBeEnabled();

    await user.click(nextButton);
    expect(await screen.findByText('No matches found')).toBeInTheDocument();
    const prevButton = screen.getByRole('button', { name: 'Previous' });
    expect(prevButton).toBeEnabled();
    expect(screen.getByRole('button', { name: 'Next' })).toBeDisabled();

    await user.click(prevButton);
    expect(await screen.findByText('TMDB Result 1')).toBeInTheDocument();
    unmount();

    explicitHasMore = false;
    renderRoute('/?q=tmdb');
    expect(await screen.findByText('TMDB Result 1')).toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Next' })).not.toBeInTheDocument();
  });

  it('invalidates auth-status on request creation and fetches admin users lazily only when Advanced Options expands', async () => {
    const user = userEvent.setup();
    let usersFetchCount = 0;
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'admin' }));
      }
      if (url.startsWith('/api/v1/requests/options?')) {
        return Response.json({ has4k: false, items: [] });
      }
      if (url.endsWith('/api/v1/users')) {
        usersFetchCount += 1;
        return Response.json({
          items: [
            {
              id: '2',
              username: 'alice',
              displayName: 'Alice',
              role: 'user',
              allowAdult: false,
              autoApprove: false,
              quotaLimit: 5,
              enabled: true,
            },
          ],
        });
      }
      if (url.endsWith('/api/v1/requests') && init?.method === 'POST') {
        return Response.json({ id: 'req-1', status: 'approved' }, { status: 201 });
      }
      return Response.json({
        mediaType: 'movie',
        providerId: 'tmdb',
        externalId: '999',
        title: 'Lazy Users Film',
        availabilityStatus: 'none',
      });
    });

    const { queryClient } = renderRoute('/media/movie/tmdb/999', { role: 'admin' });
    const invalidateSpy = vi.spyOn(queryClient, 'invalidateQueries');
    expect(await screen.findByRole('heading', { name: 'Lazy Users Film' })).toBeInTheDocument();
    expect(usersFetchCount).toBe(0);

    await user.click(screen.getByRole('button', { name: 'Request' }));
    await waitFor(() =>
      expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ['auth-status'] }),
    );

    await user.click(screen.getByRole('button', { name: 'Advanced Options' }));
    expect(await screen.findByRole('option', { name: /Alice/i })).toBeInTheDocument();
    expect(usersFetchCount).toBe(1);
  });
});
