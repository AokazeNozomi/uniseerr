import { screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { makeAuthStatus, renderWithAuth } from '../../test/renderWithAuth';
import { LibraryPage } from './LibraryPage';

function renderLibraryPage(role: 'admin' | 'user') {
  const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
    const url = typeof input === 'string' ? input : input.toString();
    if (url.endsWith('/api/v1/auth/status')) {
      return Response.json(
        makeAuthStatus({
          id: role === 'admin' ? 'a1' : 'u1',
          username: role === 'admin' ? 'admin' : 'alice',
          role,
        }),
      );
    }
    if (url.includes('/api/v1/library/sync')) {
      return new Response(JSON.stringify({ ok: true }), { status: 200 });
    }
    if (url.includes('/api/v1/library')) {
      return new Response(
        JSON.stringify({ items: [], total: 0, limit: 100, offset: 0, hasMore: false }),
        { status: 200 },
      );
    }
    return new Response(JSON.stringify({ ok: true }), { status: 200 });
  });

  renderWithAuth(<LibraryPage />);

  return fetchMock;
}

describe('LibraryPage Sync Library RBAC', () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  it('hides Sync Library button for non-admin users', async () => {
    renderLibraryPage('user');

    expect(await screen.findByText('No synced library items')).toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Sync Library' })).not.toBeInTheDocument();
    expect(
      screen.getByText('Ask an administrator to connect media servers and sync the library.'),
    ).toBeInTheDocument();
  });

  it('shows Sync Library button for admins and calls POST /api/v1/library/sync', async () => {
    const user = userEvent.setup();
    const fetchMock = renderLibraryPage('admin');

    const syncButton = await screen.findByRole('button', { name: 'Sync Library' });
    await user.click(syncButton);

    expect(
      fetchMock.mock.calls.some(
        ([url, init]) => String(url).endsWith('/api/v1/library/sync') && init?.method === 'POST',
      ),
    ).toBe(true);
  });
});

describe('LibraryPage pagination', () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  it('paginates with Previous/Next buttons, shows range/total, and resets offset on filter change', async () => {
    const user = userEvent.setup();
    const libraryUrls: string[] = [];

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(
          makeAuthStatus({ id: 'u1', username: 'alice', role: 'user' }),
        );
      }
      if (url.includes('/api/v1/library')) {
        libraryUrls.push(url);
        const parsed = new URL(url, 'http://localhost');
        const offset = Number(parsed.searchParams.get('offset') ?? '0');
        const mediaType = parsed.searchParams.get('mediaType');
        if (mediaType === 'manga') {
          return Response.json({
            items: [
              {
                id: 'manga:anilist:1',
                mediaType: 'manga',
                providerId: 'anilist',
                externalId: '1',
                title: 'Manga Item 1',
              },
            ],
            total: 1,
            limit: 100,
            offset,
            hasMore: false,
          });
        }
        const count = offset === 0 ? 100 : 50;
        return Response.json({
          items: Array.from({ length: count }, (_, idx) => ({
            id: `movie:tmdb:${offset + idx + 1}`,
            mediaType: 'movie',
            providerId: 'tmdb',
            externalId: String(offset + idx + 1),
            title: `Movie ${offset + idx + 1}`,
          })),
          total: 150,
          limit: 100,
          offset,
          hasMore: offset + count < 150,
        });
      }
      return Response.json({ ok: true });
    });

    renderWithAuth(<LibraryPage />);

    expect(await screen.findByText('Showing 1–100 of 150')).toBeInTheDocument();
    const prevButton = screen.getByRole('button', { name: 'Previous' });
    const nextButton = screen.getByRole('button', { name: 'Next' });
    expect(prevButton).toBeDisabled();
    expect(nextButton).toBeEnabled();
    expect(libraryUrls.at(-1)).toContain('limit=100');
    expect(libraryUrls.at(-1)).toContain('offset=0');

    await user.click(nextButton);
    expect(await screen.findByText('Showing 101–150 of 150')).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Previous' })).toBeEnabled();
    expect(screen.getByRole('button', { name: 'Next' })).toBeDisabled();
    expect(libraryUrls.at(-1)).toContain('offset=100');

    // Switching filter resets offset back to 0.
    await user.click(screen.getByRole('button', { name: 'Manga' }));
    expect(await screen.findByText('Showing 1–1 of 1')).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Previous' })).toBeDisabled();
    expect(screen.getByRole('button', { name: 'Next' })).toBeDisabled();
    expect(libraryUrls.at(-1)).toContain('mediaType=manga');
    expect(libraryUrls.at(-1)).toContain('offset=0');

    // Return to All and verify previous/next navigation works from page 1.
    await user.click(screen.getByRole('button', { name: 'All' }));
    expect(await screen.findByText('Showing 1–100 of 150')).toBeInTheDocument();
    await user.click(screen.getByRole('button', { name: 'Next' }));
    expect(await screen.findByText('Showing 101–150 of 150')).toBeInTheDocument();
    await user.click(screen.getByRole('button', { name: 'Previous' }));
    expect(await screen.findByText('Showing 1–100 of 150')).toBeInTheDocument();
  });

  it('keeps pagination controls visible on an empty page when offset > 0 and returns to offset=0 on Previous', async () => {
    const user = userEvent.setup();
    const libraryUrls: string[] = [];

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(
          makeAuthStatus({ id: 'u1', username: 'alice', role: 'user' }),
        );
      }
      if (url.includes('/api/v1/library')) {
        libraryUrls.push(url);
        const parsed = new URL(url, 'http://localhost');
        const offset = Number(parsed.searchParams.get('offset') ?? '0');
        if (offset > 0) {
          return Response.json({
            items: [],
            total: 10,
            limit: 100,
            offset,
            hasMore: false,
          });
        }
        return Response.json({
          items: Array.from({ length: 100 }, (_, idx) => ({
            id: `movie:tmdb:${idx + 1}`,
            mediaType: 'movie',
            providerId: 'tmdb',
            externalId: String(idx + 1),
            title: `Movie ${idx + 1}`,
          })),
          total: 101,
          limit: 100,
          offset: 0,
          hasMore: true,
        });
      }
      return Response.json({ ok: true });
    });

    renderWithAuth(<LibraryPage />);

    expect(await screen.findByText('Showing 1–100 of 101')).toBeInTheDocument();
    await user.click(screen.getByRole('button', { name: 'Next' }));

    expect(await screen.findByText('No items on this page')).toBeInTheDocument();
    expect(screen.queryByText('No synced library items')).not.toBeInTheDocument();
    expect(screen.getByText('Showing 0–0 of 10')).toBeInTheDocument();
    const prevButton = screen.getByRole('button', { name: 'Previous' });
    const nextButton = screen.getByRole('button', { name: 'Next' });
    expect(prevButton).toBeEnabled();
    expect(nextButton).toBeDisabled();
    expect(libraryUrls.at(-1)).toContain('offset=100');

    await user.click(prevButton);
    expect(await screen.findByText('Showing 1–100 of 101')).toBeInTheDocument();
    expect(libraryUrls.at(-1)).toContain('offset=0');
  });
});

describe('LibraryPage capabilities and LRC mode normalization', () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  it('renders derived capability actions and toggles lrcMode between en-only and bilingual', async () => {
    const user = userEvent.setup();
    const actionRequests: Array<{ url: string; body: unknown }> = [];

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(
          makeAuthStatus({ id: 'u1', username: 'alice', role: 'user' }),
        );
      }
      if (url.includes('/lrc')) {
        actionRequests.push({
          url,
          body: init?.body ? JSON.parse(String(init.body)) : undefined,
        });
        return Response.json({ ok: true });
      }
      if (url.includes('/api/v1/library')) {
        return Response.json({
          items: [
            {
              id: 'audio:asmr-200:A-1',
              mediaType: 'audio',
              providerId: 'asmr-200',
              externalId: 'A-1',
              title: 'Voicework 1',
              lrcMode: 'en-only',
              capabilities: {
                hydrate: true,
                generateSubtitles: true,
                lrcToggle: true,
                extrasGallery: true,
              },
            },
          ],
          total: 1,
          limit: 100,
          offset: 0,
          hasMore: false,
        });
      }
      return Response.json({ ok: true });
    });

    renderWithAuth(<LibraryPage />);

    expect(await screen.findByRole('button', { name: 'Hydrate' })).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Generate Subs' })).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Extras Gallery' })).toBeInTheDocument();
    const lrcButton = screen.getByRole('button', { name: 'Switch to Bilingual LRC' });
    await user.click(lrcButton);

    expect(actionRequests).toHaveLength(1);
    expect(actionRequests[0].body).toEqual({ lrcMode: 'bilingual' });
  });
});
