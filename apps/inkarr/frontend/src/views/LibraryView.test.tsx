import { fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { LibraryView } from './LibraryView';
import { jsonResponse } from '../test/http_fixtures';

describe('LibraryView', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
  });

  it('displays counts, canonical IDs, hydration badge, and triggers hydrate, reinject, and rescan actions', async () => {
    const user = userEvent.setup();
    let isHydrated = false;
    let hasComicInfo = false;
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/library?page=1&limit=50') {
        return jsonResponse({
          items: [
            {
              externalId: 'manga-1',
              providerId: 'local',
              canonicalIds: { local: 'manga-1', anilist: '105398', mal: '115714' },
              title: 'Sample Manga Volume',
              isAdult: false,
              mediaServerHint: 'komga',
              capabilitiesState: {
                authors: ['Example Author', 'Co Author'],
                artists: ['Example Artist'],
                tags: ['slice-of-life'],
                relativePath: 'Sample Manga Volume',
                chapterCount: 12,
                pageCount: 248,
                ...(isHydrated ? { hydrationStatus: 'hydrated' } : {}),
                hasComicInfo,
              },
              updatedAt: '2026-12-01T00:00:00Z',
            },
          ],
        });
      }
      if (url === '/api/v1/library/manga-1/actions/hydrate' && init?.method === 'POST') {
        isHydrated = true;
        return jsonResponse({
          ok: true,
          message: 'AniList metadata hydrated.',
          data: { hydrationStatus: 'hydrated' },
        });
      }
      if (url === '/api/v1/library/manga-1/actions/reinject_comicinfo' && init?.method === 'POST') {
        hasComicInfo = true;
        return jsonResponse({
          ok: true,
          message: 'ComicInfo.xml re-injected.',
        });
      }
      if (url === '/api/v1/library/scan' && init?.method === 'POST') {
        return jsonResponse({
          ok: true,
          scannedWorks: 3,
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    render(<LibraryView />);

    expect(await screen.findByText('Sample Manga Volume')).toBeInTheDocument();
    expect(screen.getByText('Example Author, Co Author')).toBeInTheDocument();
    expect(screen.getByText('12 chapters')).toBeInTheDocument();
    expect(screen.getByText('248 pages')).toBeInTheDocument();
    expect(screen.getByText('anilist: 105398')).toBeInTheDocument();
    expect(screen.getByText('mal: 115714')).toBeInTheDocument();
    expect(screen.getByText('Not Hydrated')).toBeInTheDocument();

    await user.click(screen.getByRole('button', { name: 'Hydrate Metadata' }));
    expect(await screen.findByText('AniList metadata hydrated.')).toBeInTheDocument();
    expect(screen.getByText('Hydrated')).toBeInTheDocument();
    expect(fetchMock).toHaveBeenCalledWith(
      '/api/v1/library/manga-1/actions/hydrate',
      expect.objectContaining({
        method: 'POST',
        body: JSON.stringify({ providerId: 'local' }),
      }),
    );

    await user.click(screen.getByRole('button', { name: 'Re-inject ComicInfo' }));
    expect(await screen.findByText('ComicInfo.xml re-injected.')).toBeInTheDocument();
    expect(screen.getByText('ComicInfo.xml')).toBeInTheDocument();
    expect(fetchMock).toHaveBeenCalledWith(
      '/api/v1/library/manga-1/actions/reinject_comicinfo',
      expect.objectContaining({
        method: 'POST',
        body: JSON.stringify({ providerId: 'local' }),
      }),
    );

    await user.click(screen.getByRole('button', { name: 'Rescan Library' }));
    await waitFor(() => {
      expect(fetchMock).toHaveBeenCalledWith(
        '/api/v1/library/scan',
        expect.objectContaining({ method: 'POST', body: '{}' }),
      );
    });
    expect(await screen.findByText('Library scan completed (3 works).')).toBeInTheDocument();
  });

  it('derives hydrated status from hydratedSource/hydratedExternalId and maps hasComicInfo', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/library?page=1&limit=50') {
        return jsonResponse({
          items: [
            {
              externalId: 'manga-2',
              providerId: 'local',
              canonicalIds: { local: 'manga-2', anilist: '99999' },
              title: 'Hydrated Series',
              subtitle: 'Fallback Subtitle',
              isAdult: false,
              mediaServerHint: 'komga:series:s1',
              capabilitiesState: {
                authors: ['Author One', 'Author Two'],
                artists: [],
                tags: ['action'],
                relativePath: 'Hydrated Series',
                chapterCount: 4,
                pageCount: 80,
                hydratedSource: 'anilist',
                hydratedExternalId: '99999',
                hasComicInfo: true,
              },
              updatedAt: '2026-12-02T00:00:00Z',
            },
          ],
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    render(<LibraryView />);

    expect(await screen.findByText('Hydrated Series')).toBeInTheDocument();
    expect(screen.getByText('Author One, Author Two')).toBeInTheDocument();
    expect(screen.getByText('Hydrated')).toBeInTheDocument();
    expect(screen.getByText('ComicInfo.xml')).toBeInTheDocument();
  });

  it('keys works by providerId:externalId so busy state does not collide across providers', async () => {
    const user = userEvent.setup();
    const consoleError = vi.spyOn(console, 'error').mockImplementation(() => {});
    let resolveHydrate!: (value: Response) => void;
    const hydratePromise = new Promise<Response>((resolve) => {
      resolveHydrate = resolve;
    });

    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/library?page=1&limit=50') {
        return jsonResponse({
          items: [
            {
              externalId: 'shared-100',
              providerId: 'provider-a',
              canonicalIds: {},
              title: 'Work From Provider A',
              capabilitiesState: { chapterCount: 1, pageCount: 20 },
            },
            {
              externalId: 'shared-100',
              providerId: 'provider-b',
              canonicalIds: {},
              title: 'Work From Provider B',
              capabilitiesState: { chapterCount: 2, pageCount: 40 },
            },
          ],
        });
      }
      if (url === '/api/v1/library/shared-100/actions/hydrate' && init?.method === 'POST') {
        return hydratePromise;
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    render(<LibraryView />);

    const cardA = (await screen.findByText('Work From Provider A')).closest('article')!;
    const cardB = screen.getByText('Work From Provider B').closest('article')!;

    await user.click(within(cardA).getByRole('button', { name: 'Hydrate Metadata' }));

    expect(within(cardA).getByRole('button', { name: 'Hydrate Metadata' })).toBeDisabled();
    expect(within(cardA).getByRole('button', { name: 'Re-inject ComicInfo' })).toBeDisabled();
    expect(within(cardB).getByRole('button', { name: 'Hydrate Metadata' })).toBeEnabled();
    expect(within(cardB).getByRole('button', { name: 'Re-inject ComicInfo' })).toBeEnabled();

    resolveHydrate(jsonResponse({ ok: true, message: 'Hydrated A.' }));

    expect(await screen.findByText('Hydrated A.')).toBeInTheDocument();
    expect(fetchMock).toHaveBeenCalledWith(
      '/api/v1/library/shared-100/actions/hydrate',
      expect.objectContaining({
        method: 'POST',
        body: JSON.stringify({ providerId: 'provider-a' }),
      }),
    );
    expect(within(cardA).getByRole('button', { name: 'Hydrate Metadata' })).toBeEnabled();
    expect(consoleError).not.toHaveBeenCalledWith(
      expect.stringContaining('two children with the same key'),
      expect.anything(),
    );
  });

  it('renders lazy cover images, falls back to placeholder on error, and updates coverUrl after hydration', async () => {
    const user = userEvent.setup();
    let hydrated = false;
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/library?page=1&limit=50') {
        return jsonResponse({
          items: [
            {
              externalId: 'cover-work',
              providerId: 'local',
              canonicalIds: { local: 'cover-work' },
              title: 'Cover Series',
              coverUrl: hydrated
                ? '/api/v1/library/cover-work/cover?providerId=local&ref=abcdef'
                : '/api/v1/library/cover-work/cover?providerId=local',
              capabilitiesState: {
                chapterCount: 2,
                pageCount: 40,
                ...(hydrated ? { hydratedSource: 'anilist', hydratedExternalId: '123' } : {}),
              },
            },
          ],
        });
      }
      if (url === '/api/v1/library/cover-work/actions/hydrate' && init?.method === 'POST') {
        hydrated = true;
        return jsonResponse({ ok: true, message: 'Hydrated.' });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    render(<LibraryView />);

    const initialImg = await screen.findByRole('img', { name: 'Cover Series' });
    expect(initialImg).toHaveAttribute('loading', 'lazy');
    expect(initialImg).toHaveAttribute('src', '/api/v1/library/cover-work/cover?providerId=local');

    fireEvent.error(initialImg);
    expect(screen.queryByRole('img', { name: 'Cover Series' })).not.toBeInTheDocument();

    await user.click(screen.getByRole('button', { name: 'Hydrate Metadata' }));
    const updatedImg = await screen.findByRole('img', { name: 'Cover Series' });
    expect(updatedImg).toHaveAttribute(
      'src',
      '/api/v1/library/cover-work/cover?providerId=local&ref=abcdef',
    );
  });
});
