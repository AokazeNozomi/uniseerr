import { fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { ToastProvider } from '@uniseerr/arr-ui';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { jsonResponse } from '../test/http_fixtures';
import { LibraryView } from './LibraryView';

function renderWithToast(ui: React.ReactElement) {
  return render(<ToastProvider>{ui}</ToastProvider>);
}

describe('LibraryView', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
  });

  it('defaults to dense sortable table, renders real covers with fallback, and opens SlideOverDrawer with tags and actions', async () => {
    const user = userEvent.setup();
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/library') {
        return jsonResponse({
          items: [
            {
              externalId: 'work-1',
              providerId: 'sample-audio',
              canonicalIds: { 'sample-audio': 'work-1', workCode: 'RJ00012345' },
              title: 'Rainy Evening Café',
              subtitle: 'Sample Circle',
              coverUrl: '/api/v1/library/work-1/cover?providerId=sample-audio',
              isAdult: false,
              capabilitiesState: {
                trackCount: 6,
                hasScripts: true,
                hasExtras: true,
                extrasCount: 3,
                voiceActors: ['Sample Actor'],
                tags: ['rain', 'binaural'],
                format: 'FLAC',
                lrcMode: 'en-only',
                subtitlesStatus: 'unavailable',
              },
              updatedAt: '2026-12-01T00:00:00Z',
            },
            {
              externalId: 'work-2',
              providerId: 'sample-audio',
              canonicalIds: { 'sample-audio': 'work-2', workCode: 'RJ00099999' },
              title: 'Alpine Wind',
              subtitle: 'Mountain Studio',
              isAdult: true,
              capabilitiesState: {
                trackCount: 12,
                hasScripts: false,
                hasExtras: false,
                extrasCount: 0,
                tags: ['wind'],
                format: 'MP3',
                lrcMode: 'bilingual',
                subtitlesStatus: 'ready',
              },
              updatedAt: '2026-12-02T00:00:00Z',
            },
          ],
        });
      }
      if (
        url === '/api/v1/library/work-1/actions/generate_subtitles?providerId=sample-audio' &&
        init?.method === 'POST'
      ) {
        return jsonResponse({
          ok: true,
          message: 'Subtitle job queued.',
          data: { status: 'pending_worker' },
        });
      }
      if (
        url === '/api/v1/library/work-1/actions/set_lrc_mode?providerId=sample-audio' &&
        init?.method === 'POST'
      ) {
        return jsonResponse({
          ok: true,
          message: 'Switched to Bilingual.',
          data: { lrcMode: 'bilingual' },
        });
      }
      if (url === '/api/v1/library/work-1/extras?providerId=sample-audio') {
        return jsonResponse({
          items: [
            {
              relativePath: 'booklet/page1.png',
              name: 'page1.png',
              sizeBytes: 204800,
              isRasterImage: true,
              contentType: 'image/png',
            },
            {
              relativePath: 'booklet/page2.jpg',
              name: 'page2.jpg',
              sizeBytes: 102400,
              isRasterImage: true,
              contentType: 'image/jpeg',
            },
            {
              relativePath: 'notes/readme.txt',
              name: 'readme.txt',
              sizeBytes: 512,
              isRasterImage: false,
              contentType: 'application/octet-stream',
            },
            {
              relativePath: 'bonus/outtake.flac',
              name: 'outtake.flac',
              sizeBytes: 409600,
              isRasterImage: false,
              contentType: 'application/octet-stream',
            },
            {
              relativePath: 'misc/data.bin',
              name: 'data.bin',
              sizeBytes: 128,
              isRasterImage: false,
              contentType: 'application/octet-stream',
            },
          ],
        });
      }
      if (
        url === '/api/v1/library/work-1/actions/export_extras_cbz?providerId=sample-audio' &&
        init?.method === 'POST'
      ) {
        return jsonResponse({
          ok: true,
          message: 'Saved CBZ to Doujinshi.',
          data: { fileName: '[RJ00012345] Rainy Evening Café - Extras.cbz' },
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    renderWithToast(<LibraryView />);

    // Table view is default
    const table = await screen.findByRole('table');
    expect(screen.getByRole('button', { name: 'Table view' })).toHaveAttribute('aria-pressed', 'true');
    expect(screen.getByRole('button', { name: 'Grid view' })).toHaveAttribute('aria-pressed', 'false');

    // No noisy offline badge — muted dash instead
    expect(within(table).queryByText(/KeigoSub: Offline/i)).not.toBeInTheDocument();
    expect(within(table).getByLabelText('Subtitle service offline or unconfigured')).toHaveTextContent('—');

    // Real cover renders and gracefully falls back on error
    const coverImg = within(table).getByAltText('Rainy Evening Café');
    expect(coverImg).toHaveAttribute('src', '/api/v1/library/work-1/cover?providerId=sample-audio');
    fireEvent.error(coverImg);
    expect(within(table).getByLabelText('Rainy Evening Café audio placeholder')).toBeInTheDocument();

    // Missing cover renders fallback immediately
    expect(within(table).getByLabelText('Alpine Wind audio placeholder')).toBeInTheDocument();

    // Sort by Tracks descending
    const tracksHeaderButton = within(table).getByRole('button', { name: /Tracks/i });
    await user.click(tracksHeaderButton);
    const rowsAfterSort = within(table).getAllByRole('row');
    expect(rowsAfterSort[1]).toHaveTextContent('Alpine Wind');
    expect(rowsAfterSort[2]).toHaveTextContent('Rainy Evening Café');
    expect(tracksHeaderButton.closest('th')).toHaveAttribute('aria-sort', 'descending');

    // Grid toggle
    await user.click(screen.getByRole('button', { name: 'Grid view' }));
    expect(screen.queryByRole('table')).not.toBeInTheDocument();
    expect(screen.getByText('Rainy Evening Café').closest('article')).not.toBeNull();

    // Open SlideOverDrawer Work Detail
    await user.click(screen.getByText('Rainy Evening Café'));
    const drawer = await screen.findByRole('dialog', { name: 'Rainy Evening Café' });
    expect(within(drawer).getByText('rain')).toBeInTheDocument();
    expect(within(drawer).getByText('binaural')).toBeInTheDocument();
    expect(within(drawer).getByText('Sample Actor')).toBeInTheDocument();
    expect(within(drawer).getAllByText('RJ00012345').length).toBeGreaterThanOrEqual(1);
    expect(within(drawer).getByText('Available')).toBeInTheDocument();

    await user.click(within(drawer).getByRole('button', { name: 'Generate Subtitles' }));
    expect(await screen.findAllByText('Subtitle job queued.')).not.toHaveLength(0);
    expect(within(drawer).getByText('Queued')).toBeInTheDocument();

    await user.click(within(drawer).getByRole('button', { name: 'Switch to Bilingual LRC' }));
    expect(await screen.findAllByText('Switched to Bilingual.')).not.toHaveLength(0);
    expect(fetchMock).toHaveBeenCalledWith(
      '/api/v1/library/work-1/actions/set_lrc_mode?providerId=sample-audio',
      expect.objectContaining({
        method: 'POST',
        body: JSON.stringify({ lrcMode: 'bilingual' }),
      }),
    );

    // Open WorkExtrasModal from drawer and test file-type filters + ImageLightbox
    await user.click(within(drawer).getByRole('button', { name: /Extras \(3\)/i }));
    const extrasModal = await screen.findByRole('dialog', { name: 'Rainy Evening Café — Extras' });
    expect(await within(extrasModal).findByAltText('page1.png')).toBeInTheDocument();
    expect(within(extrasModal).getByText('readme.txt')).toBeInTheDocument();
    expect(within(extrasModal).getByText('outtake.flac')).toBeInTheDocument();
    expect(within(extrasModal).getByText('data.bin')).toBeInTheDocument();

    await user.click(within(extrasModal).getByRole('button', { name: /Text\s*1/i }));
    expect(within(extrasModal).getByText('readme.txt')).toBeInTheDocument();
    expect(within(extrasModal).queryByAltText('page1.png')).not.toBeInTheDocument();

    await user.click(within(extrasModal).getByRole('button', { name: /Audio\s*1/i }));
    expect(within(extrasModal).getByText('outtake.flac')).toBeInTheDocument();
    expect(within(extrasModal).queryByText('readme.txt')).not.toBeInTheDocument();

    await user.click(within(extrasModal).getByRole('button', { name: /Other\s*1/i }));
    expect(within(extrasModal).getByText('data.bin')).toBeInTheDocument();

    await user.click(within(extrasModal).getByRole('button', { name: /Images\s*2/i }));
    await user.click(within(extrasModal).getByRole('button', { name: 'Preview page1.png' }));
    const lightbox = await screen.findByRole('dialog', { name: 'page1.png' });
    expect(within(lightbox).getByText('1 / 2')).toBeInTheDocument();

    await user.keyboard('{ArrowRight}');
    expect(await screen.findByRole('dialog', { name: 'page2.jpg' })).toBeInTheDocument();
    expect(screen.getByText('2 / 2')).toBeInTheDocument();

    await user.keyboard('{Escape}');
    await waitFor(() => {
      expect(screen.queryByRole('dialog', { name: 'page2.jpg' })).not.toBeInTheDocument();
    });

    await user.click(within(extrasModal).getByRole('button', { name: 'Save CBZ to Doujinshi' }));
    expect(await within(extrasModal).findByText('Saved CBZ to Doujinshi.')).toBeInTheDocument();
  });

  it('wires Rescan button, filters by rating/subtitle/status, and runs bulk actions with toast summary', async () => {
    const user = userEvent.setup();
    let scanCalls = 0;

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/library') {
        return jsonResponse({
          items: [
            {
              externalId: 'w-1',
              providerId: 'prov-a',
              title: 'Alpha Soundscape',
              isAdult: false,
              capabilitiesState: {
                trackCount: 3,
                hasScripts: true,
                extrasCount: 0,
                format: 'FLAC',
                lrcMode: 'en-only',
                subtitlesStatus: 'none',
              },
            },
            {
              externalId: 'w-2',
              providerId: 'prov-a',
              title: 'Beta Adult Track',
              isAdult: true,
              capabilitiesState: {
                trackCount: 5,
                hasScripts: false,
                extrasCount: 2,
                format: 'MP3',
                lrcMode: 'bilingual',
                subtitlesStatus: 'ready',
              },
            },
          ],
        });
      }
      if (url === '/api/v1/library/scan' && init?.method === 'POST') {
        scanCalls += 1;
        return jsonResponse({ ok: true, scannedWorks: 2 });
      }
      if (url.includes('/actions/generate_subtitles') && init?.method === 'POST') {
        return jsonResponse({ ok: true, message: 'Queued', data: { status: 'queued' } });
      }
      if (url.includes('/actions/set_lrc_mode') && init?.method === 'POST') {
        return jsonResponse({ ok: true, message: 'Switched', data: { lrcMode: 'bilingual' } });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    renderWithToast(<LibraryView />);
    expect(await screen.findByText('Alpha Soundscape')).toBeInTheDocument();

    // Rescan triggers POST /api/v1/library/scan + toast feedback
    await user.click(screen.getByRole('button', { name: 'Rescan' }));
    await waitFor(() => expect(scanCalls).toBe(1));
    expect((await screen.findAllByText('Rescanned library (2 works).')).length).toBeGreaterThanOrEqual(1);

    // Filter by 18+
    await user.selectOptions(screen.getByLabelText('Filter by content rating'), 'adult');
    expect(screen.queryByText('Alpha Soundscape')).not.toBeInTheDocument();
    expect(screen.getByText('Beta Adult Track')).toBeInTheDocument();

    // Reset rating, filter by subtitle state
    await user.selectOptions(screen.getByLabelText('Filter by content rating'), 'all');
    await user.selectOptions(screen.getByLabelText('Filter by subtitle state'), 'ready');
    expect(screen.queryByText('Alpha Soundscape')).not.toBeInTheDocument();
    expect(screen.getByText('Beta Adult Track')).toBeInTheDocument();

    // Reset subtitle filter, filter by work status (lossless)
    await user.selectOptions(screen.getByLabelText('Filter by subtitle state'), 'all');
    await user.selectOptions(screen.getByLabelText('Filter by work status'), 'lossless');
    expect(screen.getByText('Alpha Soundscape')).toBeInTheDocument();
    expect(screen.queryByText('Beta Adult Track')).not.toBeInTheDocument();

    // Clear filter and bulk select all
    await user.selectOptions(screen.getByLabelText('Filter by work status'), 'all');
    await user.click(screen.getByRole('checkbox', { name: 'Select all visible works' }));

    const bulkBar = await screen.findByRole('region', { name: 'Bulk actions' });
    expect(within(bulkBar).getByText('2 selected')).toBeInTheDocument();

    await user.click(within(bulkBar).getByRole('button', { name: 'Generate Subtitles' }));
    expect((await screen.findAllByText('Queued subtitles for 2 works.')).length).toBeGreaterThanOrEqual(1);

    // Re-select and switch LRC mode
    await user.click(screen.getByRole('checkbox', { name: 'Select all visible works' }));
    await user.click(screen.getByRole('button', { name: 'Switch LRC Mode' }));
    expect((await screen.findAllByText('Switched LRC mode for 2 works.')).length).toBeGreaterThanOrEqual(1);
  });

  it('guards CBZ export feedback when switching works while export is in flight', async () => {
    const user = userEvent.setup();
    let resolveWork1Export!: (value: Response) => void;

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/library') {
        return jsonResponse({
          items: [
            {
              externalId: 'work-1',
              providerId: 'sample-audio',
              title: 'First Work',
              capabilitiesState: { trackCount: 1, extrasCount: 1 },
            },
            {
              externalId: 'work-2',
              providerId: 'sample-audio',
              title: 'Second Work',
              capabilitiesState: { trackCount: 2, extrasCount: 1 },
            },
          ],
        });
      }
      if (
        url === '/api/v1/library/work-1/extras?providerId=sample-audio' ||
        url === '/api/v1/library/work-2/extras?providerId=sample-audio'
      ) {
        return jsonResponse({
          items: [
            {
              relativePath: 'art.jpg',
              name: 'art.jpg',
              sizeBytes: 1024,
              isRasterImage: true,
              contentType: 'image/jpeg',
            },
          ],
        });
      }
      if (
        url === '/api/v1/library/work-1/actions/export_extras_cbz?providerId=sample-audio' &&
        init?.method === 'POST'
      ) {
        return new Promise<Response>((resolve) => {
          resolveWork1Export = resolve;
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    renderWithToast(<LibraryView />);
    const firstExtrasButton = await screen.findByRole('button', { name: 'Extras for First Work' });
    const secondExtrasButton = screen.getByRole('button', { name: 'Extras for Second Work' });

    await user.click(firstExtrasButton);
    const firstDialog = await screen.findByRole('dialog', { name: 'First Work — Extras' });
    const firstSaveButton = await within(firstDialog).findByRole('button', {
      name: 'Save CBZ to Doujinshi',
    });
    await waitFor(() => expect(firstSaveButton).toBeEnabled());
    await user.click(firstSaveButton);

    await user.click(within(firstDialog).getByRole('button', { name: 'Close modal' }));
    await user.click(secondExtrasButton);
    const secondDialog = await screen.findByRole('dialog', { name: 'Second Work — Extras' });
    const secondSaveButton = await within(secondDialog).findByRole('button', {
      name: 'Save CBZ to Doujinshi',
    });
    await waitFor(() => expect(secondSaveButton).toBeEnabled());

    resolveWork1Export(
      jsonResponse({ ok: true, message: 'Stale work-1 export complete.' }),
    );
    await waitFor(() => {
      expect(screen.queryByText('Stale work-1 export complete.')).not.toBeInTheDocument();
    });
  });

  it('disambiguates colliding externalIds via ?providerId= and updates only the targeted row', async () => {
    const user = userEvent.setup();
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/library') {
        return jsonResponse({
          items: [
            {
              externalId: 'shared-id',
              providerId: 'prov-alpha',
              title: 'Alpha Shared Work',
              capabilitiesState: {
                trackCount: 3,
                hasScripts: false,
                extrasCount: 1,
                format: 'FLAC',
                lrcMode: 'bilingual',
                subtitlesStatus: 'error',
                subtitlesError: 'Worker timeout',
              },
            },
            {
              externalId: 'shared-id',
              providerId: 'prov-beta',
              title: 'Beta Shared Work',
              capabilitiesState: {
                trackCount: 5,
                hasScripts: true,
                extrasCount: 2,
                format: 'MP3',
                lrcMode: 'en-only',
                subtitlesStatus: 'ready',
              },
            },
          ],
        });
      }
      if (
        url === '/api/v1/library/shared-id/actions/generate_subtitles?providerId=prov-alpha' &&
        init?.method === 'POST'
      ) {
        return jsonResponse({
          ok: true,
          message: 'Alpha subtitle job queued.',
          data: { status: 'queued' },
        });
      }
      if (url === '/api/v1/library/shared-id/extras?providerId=prov-beta') {
        return jsonResponse({
          items: [
            {
              relativePath: 'page1.jpg',
              name: 'page1.jpg',
              sizeBytes: 4096,
              isRasterImage: true,
              contentType: 'image/jpeg',
            },
          ],
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    renderWithToast(<LibraryView />);

    const alphaRow = (await screen.findByText('Alpha Shared Work')).closest('tr')!;
    const betaRow = screen.getByText('Beta Shared Work').closest('tr')!;

    expect(within(alphaRow).getByText('FLAC')).toBeInTheDocument();
    expect(within(alphaRow).getByText('Error')).toBeInTheDocument();
    expect(within(betaRow).getByText('MP3')).toBeInTheDocument();
    expect(within(betaRow).getByText('Ready')).toBeInTheDocument();

    await user.click(
      within(alphaRow).getByRole('button', { name: 'Generate subtitles for Alpha Shared Work' }),
    );
    expect((await screen.findAllByText('Alpha subtitle job queued.')).length).toBeGreaterThanOrEqual(1);
    expect(within(alphaRow).getByText('Queued')).toBeInTheDocument();
    expect(within(betaRow).getByText('Ready')).toBeInTheDocument();
    expect(fetchMock).toHaveBeenCalledWith(
      '/api/v1/library/shared-id/actions/generate_subtitles?providerId=prov-alpha',
      expect.objectContaining({ method: 'POST' }),
    );

    await user.click(within(betaRow).getByRole('button', { name: 'Extras for Beta Shared Work' }));
    const dialog = await screen.findByRole('dialog', { name: 'Beta Shared Work — Extras' });
    const img = await within(dialog).findByAltText('page1.jpg');
    expect(img).toHaveAttribute(
      'src',
      '/api/v1/library/shared-id/extras/page1.jpg?providerId=prov-beta',
    );
  });
});
