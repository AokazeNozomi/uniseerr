import { act, fireEvent, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { LibraryView } from './LibraryView';
import { jsonResponse } from '../test/http_fixtures';
import { renderWithProviders } from '../test/renderWithProviders';

function renderLibraryView() {
  return renderWithProviders(<LibraryView />, { initialEntries: ['/library'] });
}

describe('LibraryView', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
  });

  it('defaults to dense table view without subtitle or raw IDs, opens SlideOverDrawer, and runs Refresh Metadata, Re-inject ComicInfo, and Rescan Library with toasts', async () => {
    const user = userEvent.setup();
    let isMatched = false;
    let hasComicInfo = false;
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/library?page=1&limit=200') {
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
                relativePath: 'Manga/Sample Manga Volume',
                chapterCount: 12,
                pageCount: 248,
                ...(isMatched ? { hydrationStatus: 'hydrated' } : {}),
                hasComicInfo,
              },
              updatedAt: '2026-12-01T00:00:00Z',
            },
          ],
        });
      }
      if (url === '/api/v1/library/manga-1/actions/hydrate' && init?.method === 'POST') {
        isMatched = true;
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

    const { container } = renderLibraryView();

    const table = await screen.findByRole('table');
    expect(screen.getByRole('button', { name: 'Table view' })).toHaveAttribute('aria-pressed', 'true');
    expect(screen.queryByText(/AniList hydration/i)).not.toBeInTheDocument();
    expect(within(table).getByText('Sample Manga Volume')).toBeInTheDocument();
    expect(within(table).getByText('Example Author, Co Author')).toBeInTheDocument();
    expect(within(table).getByText('12')).toBeInTheDocument();
    expect(within(table).getByText('248')).toBeInTheDocument();
    expect(within(table).getByText('No Metadata')).toBeInTheDocument();
    expect(within(table).queryByText(/local:/i)).not.toBeInTheDocument();
    expect(within(table).queryByText('Manga/Sample Manga Volume')).not.toBeInTheDocument();
    expect(container.textContent).not.toMatch(/hydrat/i);

    await user.click(within(table).getByText('Sample Manga Volume'));

    const drawer = await screen.findByRole('dialog', { name: 'Sample Manga Volume' });
    expect(within(drawer).getByText('anilist:')).toBeInTheDocument();
    expect(within(drawer).getByText('105398')).toBeInTheDocument();
    expect(within(drawer).getByText('mal:')).toBeInTheDocument();
    expect(within(drawer).getByText('115714')).toBeInTheDocument();
    expect(within(drawer).getByText('Manga/Sample Manga Volume')).toBeInTheDocument();
    expect(within(drawer).getByText('slice-of-life')).toBeInTheDocument();

    await user.click(within(drawer).getByRole('button', { name: 'Refresh Metadata' }));
    expect(
      await screen.findByText('Refreshed metadata for "Sample Manga Volume".'),
    ).toBeInTheDocument();
    expect(within(drawer).getByText('Matched')).toBeInTheDocument();
    expect(container.textContent).not.toMatch(/hydrat/i);
    expect(fetchMock).toHaveBeenCalledWith(
      '/api/v1/library/manga-1/actions/hydrate',
      expect.objectContaining({
        method: 'POST',
        body: JSON.stringify({ providerId: 'local' }),
      }),
    );

    await user.click(within(drawer).getByRole('button', { name: 'Re-inject ComicInfo' }));
    expect(await screen.findByText('ComicInfo.xml re-injected.')).toBeInTheDocument();
    expect(within(drawer).getByText('ComicInfo.xml')).toBeInTheDocument();
    expect(fetchMock).toHaveBeenCalledWith(
      '/api/v1/library/manga-1/actions/reinject_comicinfo',
      expect.objectContaining({
        method: 'POST',
        body: JSON.stringify({ providerId: 'local' }),
      }),
    );

    await user.click(within(drawer).getByRole('button', { name: 'Close drawer' }));
    await user.click(screen.getByRole('button', { name: 'Rescan Library' }));
    await waitFor(() => {
      expect(fetchMock).toHaveBeenCalledWith(
        '/api/v1/library/scan',
        expect.objectContaining({ method: 'POST', body: '{}' }),
      );
    });
    expect(await screen.findByText('Library scan completed (3 works).')).toBeInTheDocument();
  });

  it('preserves dynamic work titles containing "hydrat" in refresh metadata toast without regex filtering', async () => {
    const user = userEvent.setup();
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/library?page=1&limit=200') {
        return jsonResponse({
          items: [
            {
              externalId: 'hyd-1',
              providerId: 'local',
              canonicalIds: {},
              title: 'Dehydration Diaries',
              capabilitiesState: { chapterCount: 1, pageCount: 10 },
            },
          ],
        });
      }
      if (url === '/api/v1/library/hyd-1/actions/hydrate' && init?.method === 'POST') {
        return jsonResponse({ ok: true });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    renderLibraryView();
    await user.click(await screen.findByText('Dehydration Diaries'));
    const drawer = screen.getByRole('dialog', { name: 'Dehydration Diaries' });
    await user.click(within(drawer).getByRole('button', { name: 'Refresh Metadata' }));
    expect(
      await screen.findByText('Refreshed metadata for "Dehydration Diaries".'),
    ).toBeInTheDocument();
  });

  it('supports grid toggle, column sorting, status filters, and debounced search', async () => {
    const user = userEvent.setup();
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/library?page=1&limit=200') {
        return jsonResponse({
          items: [
            {
              externalId: 'w-1',
              providerId: 'local',
              canonicalIds: { local: 'w-1', anilist: '101' },
              title: 'Alpha Matched',
              isAdult: false,
              capabilitiesState: {
                chapterCount: 5,
                pageCount: 100,
                hydratedSource: 'anilist',
                hydratedExternalId: '101',
              },
            },
            {
              externalId: 'w-2',
              providerId: 'local',
              canonicalIds: { local: 'w-2' },
              title: 'Beta Missing',
              isAdult: false,
              capabilitiesState: { chapterCount: 20, pageCount: 400 },
            },
            {
              externalId: 'w-3',
              providerId: 'local',
              canonicalIds: { local: 'w-3' },
              title: 'Gamma Unmatched',
              isAdult: true,
              capabilitiesState: {
                chapterCount: 1,
                pageCount: 24,
                hydrationStatus: 'unmatched',
              },
            },
            {
              externalId: 'w-4',
              providerId: 'local',
              canonicalIds: { local: 'w-4' },
              title: 'Delta Error',
              isAdult: false,
              capabilitiesState: {
                chapterCount: 8,
                pageCount: 160,
                hydrationStatus: 'error',
                hydrationError: 'AniList lookup timed out.',
              },
            },
          ],
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    renderLibraryView();

    const table = await screen.findByRole('table');
    const getRowTitles = () =>
      within(table)
        .getAllByRole('row')
        .slice(1)
        .map((row) => row.querySelector('td:nth-child(2) button')?.textContent);

    expect(getRowTitles()).toEqual([
      'Alpha Matched',
      'Beta Missing',
      'Delta Error',
      'Gamma Unmatched',
    ]);

    await user.click(within(table).getByRole('button', { name: 'Chapters' }));
    expect(getRowTitles()).toEqual([
      'Beta Missing',
      'Delta Error',
      'Alpha Matched',
      'Gamma Unmatched',
    ]);

    await user.click(within(table).getByRole('button', { name: 'Pages' }));
    await user.click(within(table).getByRole('button', { name: 'Pages' }));
    expect(getRowTitles()).toEqual([
      'Gamma Unmatched',
      'Alpha Matched',
      'Delta Error',
      'Beta Missing',
    ]);

    const filters = screen.getByRole('group', { name: 'Status filters' });
    await user.click(within(filters).getByRole('button', { name: /^Matched\s*1$/i }));
    expect(getRowTitles()).toEqual(['Alpha Matched']);

    await user.click(within(filters).getByRole('button', { name: /^No Metadata\s*1$/i }));
    expect(getRowTitles()).toEqual(['Beta Missing']);

    await user.click(within(filters).getByRole('button', { name: /^Unmatched\s*1$/i }));
    expect(getRowTitles()).toEqual(['Gamma Unmatched']);

    await user.click(within(filters).getByRole('button', { name: /^Error\s*1$/i }));
    expect(getRowTitles()).toEqual(['Delta Error']);

    await user.click(within(filters).getByRole('button', { name: /^18\+\s*1$/i }));
    expect(getRowTitles()).toEqual(['Gamma Unmatched']);

    await user.click(within(filters).getByRole('button', { name: /^All\s*4$/i }));
    expect(getRowTitles()).toHaveLength(4);

    await user.type(screen.getByLabelText('Filter library'), 'delta');
    await waitFor(() => {
      expect(getRowTitles()).toEqual(['Delta Error']);
    });

    await user.clear(screen.getByLabelText('Filter library'));
    await waitFor(() => {
      expect(getRowTitles()).toHaveLength(4);
    });

    await user.click(screen.getByRole('button', { name: 'Grid view' }));
    expect(screen.queryByRole('table')).not.toBeInTheDocument();
    expect(screen.getByText('Alpha Matched').closest('article')).not.toBeNull();
  });

  it('supports bulk selection Refresh Metadata and Re-inject ComicInfo with partial failure summary toast', async () => {
    const user = userEvent.setup();
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/library?page=1&limit=200') {
        return jsonResponse({
          items: [
            {
              externalId: 'ok-1',
              providerId: 'local',
              canonicalIds: { local: 'ok-1' },
              title: 'Work One',
              capabilitiesState: { chapterCount: 2, pageCount: 40 },
            },
            {
              externalId: 'fail-2',
              providerId: 'local',
              canonicalIds: { local: 'fail-2' },
              title: 'Work Two',
              capabilitiesState: { chapterCount: 3, pageCount: 60 },
            },
          ],
        });
      }
      if (url === '/api/v1/library/ok-1/actions/hydrate' && init?.method === 'POST') {
        return jsonResponse({ ok: true });
      }
      if (url === '/api/v1/library/fail-2/actions/hydrate' && init?.method === 'POST') {
        return jsonResponse({ error: { code: 'upstream_error', message: 'Timeout' } }, 502);
      }
      if (url === '/api/v1/library/fail-2/actions/reinject_comicinfo' && init?.method === 'POST') {
        return jsonResponse({ ok: true });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    renderLibraryView();

    await screen.findByText('Work One');
    await user.click(screen.getByLabelText('Select all visible works'));

    const bulkBar = await screen.findByRole('region', { name: 'Bulk actions' });
    expect(within(bulkBar).getByText('2 selected')).toBeInTheDocument();

    await user.click(within(bulkBar).getByRole('button', { name: 'Refresh Metadata' }));

    expect(
      await screen.findByText('Refreshed metadata for 1 of 2 works (1 failed).'),
    ).toBeInTheDocument();
    expect(within(screen.getByRole('region', { name: 'Bulk actions' })).getByText('1 selected')).toBeInTheDocument();

    await user.click(
      within(screen.getByRole('region', { name: 'Bulk actions' })).getByRole('button', {
        name: 'Re-inject ComicInfo',
      }),
    );
    expect(
      await screen.findByText('Re-injected ComicInfo.xml for 1 of 1 works.'),
    ).toBeInTheDocument();
    expect(screen.queryByRole('region', { name: 'Bulk actions' })).not.toBeInTheDocument();
  });

  it('keys works by providerId:externalId so busy state does not collide across providers', async () => {
    const user = userEvent.setup();
    const consoleError = vi.spyOn(console, 'error').mockImplementation(() => {});
    let resolveRefresh!: (value: Response) => void;
    const refreshPromise = new Promise<Response>((resolve) => {
      resolveRefresh = resolve;
    });

    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/library?page=1&limit=200') {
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
        return refreshPromise;
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    renderLibraryView();

    await user.click(await screen.findByText('Work From Provider A'));
    const drawerA = screen.getByRole('dialog', { name: 'Work From Provider A' });
    await user.click(within(drawerA).getByRole('button', { name: 'Refresh Metadata' }));

    expect(within(drawerA).getByRole('button', { name: 'Refresh Metadata' })).toBeDisabled();
    expect(within(drawerA).getByRole('button', { name: 'Re-inject ComicInfo' })).toBeDisabled();

    await user.click(within(drawerA).getByRole('button', { name: 'Close drawer' }));
    await user.click(screen.getByText('Work From Provider B'));
    const drawerB = screen.getByRole('dialog', { name: 'Work From Provider B' });

    expect(within(drawerB).getByRole('button', { name: 'Refresh Metadata' })).toBeEnabled();
    expect(within(drawerB).getByRole('button', { name: 'Re-inject ComicInfo' })).toBeEnabled();

    resolveRefresh(jsonResponse({ ok: true, message: 'Refreshed A.' }));

    expect(
      await screen.findByText('Refreshed metadata for "Work From Provider A".'),
    ).toBeInTheDocument();
    expect(fetchMock).toHaveBeenCalledWith(
      '/api/v1/library/shared-100/actions/hydrate',
      expect.objectContaining({
        method: 'POST',
        body: JSON.stringify({ providerId: 'provider-a' }),
      }),
    );
    expect(consoleError).not.toHaveBeenCalledWith(
      expect.stringContaining('two children with the same key'),
      expect.anything(),
    );
  });

  it('renders lazy cover images, falls back to placeholder on error, and updates coverUrl after metadata refresh', async () => {
    const user = userEvent.setup();
    let matched = false;
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/library?page=1&limit=200') {
        return jsonResponse({
          items: [
            {
              externalId: 'cover-work',
              providerId: 'local',
              canonicalIds: { local: 'cover-work' },
              title: 'Cover Series',
              coverUrl: matched
                ? '/api/v1/library/cover-work/cover?providerId=local&ref=abcdef'
                : '/api/v1/library/cover-work/cover?providerId=local',
              capabilitiesState: {
                chapterCount: 2,
                pageCount: 40,
                ...(matched ? { hydratedSource: 'anilist', hydratedExternalId: '123' } : {}),
              },
            },
          ],
        });
      }
      if (url === '/api/v1/library/cover-work/actions/hydrate' && init?.method === 'POST') {
        matched = true;
        return jsonResponse({ ok: true, message: 'Metadata updated.' });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    renderLibraryView();

    const initialImg = await screen.findByRole('img', { name: 'Cover Series' });
    expect(initialImg).toHaveAttribute('loading', 'lazy');
    expect(initialImg).toHaveAttribute('src', '/api/v1/library/cover-work/cover?providerId=local');

    fireEvent.error(initialImg);
    expect(screen.queryByRole('img', { name: 'Cover Series' })).not.toBeInTheDocument();

    await user.click(screen.getByText('Cover Series'));
    const drawer = screen.getByRole('dialog', { name: 'Cover Series' });
    await user.click(within(drawer).getByRole('button', { name: 'Refresh Metadata' }));

    const updatedImgs = await screen.findAllByRole('img', { name: 'Cover Series' });
    expect(updatedImgs[0]).toHaveAttribute(
      'src',
      '/api/v1/library/cover-work/cover?providerId=local&ref=abcdef',
    );
  });

  it('shows Monitored badge, toggles monitoring and runs Check Now in drawer, and runs Check Due Updates in header', async () => {
    const user = userEvent.setup();
    let monitored = true;
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/library?page=1&limit=200') {
        return jsonResponse({
          items: [
            {
              externalId: 'mon-1',
              providerId: 'ext-manga',
              canonicalIds: { 'ext-manga': 'mon-1' },
              title: 'Ongoing Series',
              capabilitiesState: {
                chapterCount: 5,
                pageCount: 100,
                monitored,
                seriesStatus: 'ongoing',
              },
            },
          ],
        });
      }
      if (url === '/api/v1/library/check-updates' && init?.method === 'POST') {
        return jsonResponse({
          checked: 1,
          enqueued: 1,
          skipped: 0,
          rateLimitedExtensions: [],
        });
      }
      if (
        url === '/api/v1/library/mon-1/monitoring?providerId=ext-manga' &&
        init?.method === 'PATCH'
      ) {
        const body = JSON.parse(String(init.body)) as { monitored: boolean };
        monitored = body.monitored;
        return jsonResponse({
          externalId: 'mon-1',
          providerId: 'ext-manga',
          canonicalIds: { 'ext-manga': 'mon-1' },
          title: 'Ongoing Series',
          capabilitiesState: {
            chapterCount: 5,
            pageCount: 100,
            monitored,
            seriesStatus: 'ongoing',
          },
        });
      }
      if (
        url === '/api/v1/library/mon-1/check-updates?providerId=ext-manga' &&
        init?.method === 'POST'
      ) {
        return jsonResponse({
          checked: 1,
          enqueued: 0,
          skipped: 0,
          newChapters: 0,
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    const { container } = renderLibraryView();

    const table = await screen.findByRole('table');
    expect(within(table).getByText('Monitored')).toBeInTheDocument();
    expect(container.textContent).not.toMatch(/hydrat/i);

    await user.click(screen.getByRole('button', { name: 'Check Due Updates' }));
    expect(await screen.findByText(/Checked 1 work.*1 update queued/i)).toBeInTheDocument();

    await user.click(within(table).getByText('Ongoing Series'));
    const drawer = await screen.findByRole('dialog', { name: 'Ongoing Series' });
    const monitorToggle = within(drawer).getByRole('switch', { name: 'Monitor New Chapters' });
    expect(monitorToggle).toHaveAttribute('aria-checked', 'true');

    await user.click(monitorToggle);
    await waitFor(() => {
      expect(monitorToggle).toHaveAttribute('aria-checked', 'false');
    });
    expect(fetchMock).toHaveBeenCalledWith(
      '/api/v1/library/mon-1/monitoring?providerId=ext-manga',
      expect.objectContaining({
        method: 'PATCH',
        body: JSON.stringify({ monitored: false }),
      }),
    );

    await user.click(within(drawer).getByRole('button', { name: 'Check Now' }));
    expect(await screen.findByText(/No new chapters found/i)).toBeInTheDocument();
  });

  it('caps bulk metadata refresh concurrency at <= 4 in-flight requests', async () => {
    const user = userEvent.setup();
    let inFlight = 0;
    let maxInFlight = 0;
    const resolvers: Array<() => void> = [];

    const items = Array.from({ length: 7 }, (_, index) => ({
      externalId: `bulk-${index + 1}`,
      providerId: 'local',
      canonicalIds: { local: `bulk-${index + 1}` },
      title: `Bulk Work ${index + 1}`,
      capabilitiesState: { chapterCount: 1, pageCount: 10 },
    }));

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/library?page=1&limit=200') {
        return jsonResponse({ items });
      }
      if (url.endsWith('/actions/hydrate') && init?.method === 'POST') {
        inFlight += 1;
        maxInFlight = Math.max(maxInFlight, inFlight);
        return new Promise<Response>((resolve) => {
          resolvers.push(() => {
            inFlight -= 1;
            resolve(jsonResponse({ ok: true }));
          });
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    renderLibraryView();
    await screen.findByText('Bulk Work 1');
    await user.click(screen.getByLabelText('Select all visible works'));
    await user.click(
      within(screen.getByRole('region', { name: 'Bulk actions' })).getByRole('button', {
        name: 'Refresh Metadata',
      }),
    );

    await waitFor(() => expect(resolvers.length).toBe(4));
    expect(maxInFlight).toBe(4);
    let completed = 0;
    while (completed < items.length) {
      const next = resolvers.shift();
      if (!next) {
        await waitFor(() => expect(resolvers.length).toBeGreaterThan(0));
        continue;
      }
      next();
      completed += 1;
      expect(inFlight).toBeLessThanOrEqual(4);
      if (completed + resolvers.length < items.length) {
        await waitFor(() => expect(resolvers.length).toBeGreaterThan(0));
      }
    }

    expect(
      await screen.findByText('Refreshed metadata for 7 of 7 works.'),
    ).toBeInTheDocument();
    expect(maxInFlight).toBe(4);
  });

  it('prunes deleted work keys from selection state when toggling another work after refetch', async () => {
    const user = userEvent.setup();
    let includeRemoved = true;

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/library?page=1&limit=200') {
        return jsonResponse({
          items: includeRemoved
            ? [
                {
                  externalId: 'keep-1',
                  providerId: 'local',
                  canonicalIds: {},
                  title: 'Kept Work',
                  capabilitiesState: { chapterCount: 1, pageCount: 10 },
                },
                {
                  externalId: 'gone-2',
                  providerId: 'local',
                  canonicalIds: {},
                  title: 'Removed Work',
                  capabilitiesState: { chapterCount: 1, pageCount: 10 },
                },
              ]
            : [
                {
                  externalId: 'keep-1',
                  providerId: 'local',
                  canonicalIds: {},
                  title: 'Kept Work',
                  capabilitiesState: { chapterCount: 1, pageCount: 10 },
                },
              ],
        });
      }
      if (url === '/api/v1/library/scan' && init?.method === 'POST') {
        return jsonResponse({ ok: true, scannedWorks: includeRemoved ? 2 : 1 });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    renderLibraryView();
    await screen.findByText('Removed Work');
    await user.click(screen.getByRole('checkbox', { name: 'Select Removed Work' }));
    expect(
      within(screen.getByRole('region', { name: 'Bulk actions' })).getByText('1 selected'),
    ).toBeInTheDocument();

    includeRemoved = false;
    await user.click(screen.getByRole('button', { name: 'Rescan Library' }));
    await waitFor(() => expect(screen.queryByText('Removed Work')).not.toBeInTheDocument());

    await user.click(screen.getByRole('checkbox', { name: 'Select Kept Work' }));
    expect(
      within(screen.getByRole('region', { name: 'Bulk actions' })).getByText('1 selected'),
    ).toBeInTheDocument();

    // Bring back the removed work ID; it must NOT resurrect as selected.
    includeRemoved = true;
    await user.click(screen.getByRole('button', { name: 'Rescan Library' }));
    expect(await screen.findByRole('checkbox', { name: 'Select Removed Work' })).not.toBeChecked();
  });

  it('keeps both rows checked when two checkbox clicks are batched in one act', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/library?page=1&limit=200') {
        return jsonResponse({
          items: [
            {
              externalId: 'batch-1',
              providerId: 'local',
              canonicalIds: {},
              title: 'Batch One',
              capabilitiesState: { chapterCount: 1, pageCount: 10 },
            },
            {
              externalId: 'batch-2',
              providerId: 'local',
              canonicalIds: {},
              title: 'Batch Two',
              capabilitiesState: { chapterCount: 1, pageCount: 10 },
            },
          ],
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    renderLibraryView();
    const cb1 = await screen.findByRole('checkbox', { name: 'Select Batch One' });
    const cb2 = screen.getByRole('checkbox', { name: 'Select Batch Two' });

    act(() => {
      fireEvent.click(cb1);
      fireEvent.click(cb2);
    });

    expect(cb1).toBeChecked();
    expect(cb2).toBeChecked();
  });

  it('preserves indeterminate state on select-all checkbox after Table -> Grid -> Table remount', async () => {
    const user = userEvent.setup();
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/library?page=1&limit=200') {
        return jsonResponse({
          items: [
            {
              externalId: 'ind-1',
              providerId: 'local',
              canonicalIds: {},
              title: 'Indeterminate One',
              capabilitiesState: { chapterCount: 1, pageCount: 10 },
            },
            {
              externalId: 'ind-2',
              providerId: 'local',
              canonicalIds: {},
              title: 'Indeterminate Two',
              capabilitiesState: { chapterCount: 1, pageCount: 10 },
            },
          ],
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    renderLibraryView();
    await screen.findByText('Indeterminate One');

    await user.click(screen.getByRole('checkbox', { name: 'Select Indeterminate One' }));
    const initialSelectAll = screen.getByRole('checkbox', {
      name: 'Select all visible works',
    }) as HTMLInputElement;
    expect(initialSelectAll.indeterminate).toBe(true);

    await user.click(screen.getByRole('button', { name: 'Grid view' }));
    expect(screen.queryByRole('table')).not.toBeInTheDocument();

    await user.click(screen.getByRole('button', { name: 'Table view' }));
    const remountedSelectAll = screen.getByRole('checkbox', {
      name: 'Select all visible works',
    }) as HTMLInputElement;
    expect(remountedSelectAll.indeterminate).toBe(true);
  });
});
