import { render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { jsonResponse } from '../test/http_fixtures';
import { LibraryView } from './LibraryView';

describe('LibraryView', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
  });

  it('triggers KeigoSub actions, normalizes unknown status to queued, and renders CBZ feedback inside Extras modal', async () => {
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
              isAdult: false,
              mediaServerHint: 'jellyfin',
              capabilitiesState: {
                trackCount: 6,
                hasScripts: true,
                hasExtras: true,
                extrasCount: 3,
                voiceActors: [],
                tags: ['rain'],
                relativePath: 'Sample Circle/work-1',
              },
              updatedAt: '2026-12-01T00:00:00Z',
            },
          ],
        });
      }
      if (url === '/api/v1/library/work-1/actions/generate_subtitles' && init?.method === 'POST') {
        return jsonResponse({
          ok: true,
          message: 'Subtitle job queued.',
          data: { status: 'pending_worker' },
        });
      }
      if (url === '/api/v1/library/work-1/actions/set_lrc_mode' && init?.method === 'POST') {
        return jsonResponse({
          ok: true,
          message: 'Switched to Bilingual.',
          data: { lrcMode: 'bilingual' },
        });
      }
      if (url === '/api/v1/library/work-1/extras') {
        return jsonResponse({
          items: [
            {
              relativePath: 'booklet/cover.png',
              name: 'cover.png',
              sizeBytes: 204800,
              isRasterImage: true,
              contentType: 'image/png',
            },
          ],
        });
      }
      if (url === '/api/v1/library/work-1/actions/export_extras_cbz' && init?.method === 'POST') {
        return jsonResponse({
          ok: true,
          message: 'Saved CBZ to Doujinshi.',
          data: { fileName: '[RJ00012345] Rainy Evening Café - Extras.cbz' },
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    render(<LibraryView />);

    expect(await screen.findByText('Rainy Evening Café')).toBeInTheDocument();
    expect(screen.getByRole('searchbox', { name: 'Filter library works' })).toBeInTheDocument();
    expect(screen.getByText('RJ00012345')).toBeInTheDocument();
    expect(screen.getByText('Scripts')).toBeInTheDocument();
    expect(screen.getByText('KeigoSub: Not Generated')).toBeInTheDocument();

    await user.click(screen.getByRole('button', { name: 'Generate Subs' }));
    expect(await screen.findByText('Subtitle job queued.')).toBeInTheDocument();
    expect(screen.getByText('KeigoSub: Queued')).toBeInTheDocument();

    await user.click(screen.getByRole('button', { name: 'Switch to Bilingual LRC' }));
    expect(await screen.findByText('Switched to Bilingual.')).toBeInTheDocument();
    expect(fetchMock).toHaveBeenCalledWith(
      '/api/v1/library/work-1/actions/set_lrc_mode',
      expect.objectContaining({
        method: 'POST',
        body: JSON.stringify({ lrcMode: 'bilingual' }),
      }),
    );
    expect(screen.getByRole('button', { name: 'Switch to EN LRC' })).toBeInTheDocument();

    await user.click(screen.getByRole('button', { name: 'Extras Gallery' }));
    const dialog = await screen.findByRole('dialog', { name: 'Rainy Evening Café — Extras' });
    const previewImage = await within(dialog).findByAltText('cover.png');
    expect(previewImage).toHaveAttribute(
      'src',
      '/api/v1/library/work-1/extras/booklet/cover.png',
    );
    expect(within(dialog).getByRole('link', { name: 'Download CBZ' })).toHaveAttribute(
      'href',
      '/api/v1/library/work-1/extras/export.cbz',
    );

    await user.click(within(dialog).getByRole('button', { name: 'Save CBZ to Doujinshi' }));
    expect(await within(dialog).findByText('Saved CBZ to Doujinshi.')).toBeInTheDocument();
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
      if (url === '/api/v1/library/work-1/extras' || url === '/api/v1/library/work-2/extras') {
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
      if (url === '/api/v1/library/work-1/actions/export_extras_cbz' && init?.method === 'POST') {
        return new Promise<Response>((resolve) => {
          resolveWork1Export = resolve;
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    render(<LibraryView />);
    const galleryButtons = await screen.findAllByRole('button', { name: 'Extras Gallery' });

    await user.click(galleryButtons[0]);
    const firstDialog = await screen.findByRole('dialog', { name: 'First Work — Extras' });
    const firstSaveButton = await within(firstDialog).findByRole('button', {
      name: 'Save CBZ to Doujinshi',
    });
    await waitFor(() => expect(firstSaveButton).toBeEnabled());
    await user.click(firstSaveButton);

    await user.click(within(firstDialog).getByRole('button', { name: 'Close modal' }));
    await user.click(galleryButtons[1]);
    const secondDialog = await screen.findByRole('dialog', { name: 'Second Work — Extras' });
    const secondSaveButton = await within(secondDialog).findByRole('button', {
      name: 'Save CBZ to Doujinshi',
    });
    await waitFor(() => expect(secondSaveButton).toBeEnabled());

    // Late completion from work-1 must not bleed notice text into work-2's modal.
    resolveWork1Export(
      jsonResponse({ ok: true, message: 'Stale work-1 export complete.' }),
    );
    await waitFor(() => {
      expect(screen.queryByText('Stale work-1 export complete.')).not.toBeInTheDocument();
    });
  });
});
