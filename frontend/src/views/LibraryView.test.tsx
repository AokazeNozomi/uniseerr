import { render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { LibraryView } from './LibraryView';

function jsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json' },
  });
}

describe('LibraryView', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
  });

  it('triggers KeigoSub actions and opens Extras gallery modal', async () => {
    const user = userEvent.setup();
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/library') {
        return jsonResponse({
          items: [
            {
              externalId: 'work-1',
              providerId: 'dlsite',
              canonicalIds: { dlsite: 'work-1', rj: 'RJ00012345' },
              title: 'Rainy Evening Café',
              subtitle: 'Sample Circle',
              isAdult: false,
              capabilitiesState: {
                trackCount: 6,
                hasScripts: true,
                extrasCount: 3,
                tags: ['rain'],
                subtitlesStatus: 'ready',
                lrcMode: 'en-only',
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
          data: { status: 'queued' },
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
    expect(screen.getByText('RJ00012345')).toBeInTheDocument();
    expect(screen.getByText('Scripts')).toBeInTheDocument();
    expect(screen.getByText('KeigoSub: Ready')).toBeInTheDocument();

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
    expect(
      await screen.findByRole('dialog', { name: 'Rainy Evening Café — Extras' }),
    ).toBeInTheDocument();
    const previewImage = await screen.findByAltText('cover.png');
    expect(previewImage).toHaveAttribute(
      'src',
      '/api/v1/library/work-1/extras/booklet/cover.png',
    );
    expect(screen.getByRole('link', { name: 'Download CBZ' })).toHaveAttribute(
      'href',
      '/api/v1/library/work-1/extras/export.cbz',
    );

    await user.click(screen.getByRole('button', { name: 'Save CBZ to Doujinshi' }));
    await waitFor(() => {
      expect(fetchMock).toHaveBeenCalledWith(
        '/api/v1/library/work-1/actions/export_extras_cbz',
        expect.objectContaining({ method: 'POST' }),
      );
    });
  });
});
