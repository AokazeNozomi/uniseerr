import { screen, waitFor } from '@testing-library/react';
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
    if (url.includes('/api/v1/instances')) {
      return Response.json({ items: [] });
    }
    if (url.includes('/api/v1/library/sync')) {
      return Response.json({ ok: true });
    }
    if (url.includes('/api/v1/library')) {
      return Response.json({ items: [], total: 0, limit: 100, offset: 0, hasMore: false });
    }
    return Response.json({ ok: true });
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

describe('LibraryPage pagination and server-backed filtering', () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  it('paginates with Previous/Next buttons, shows range/total, and resets offset on filter change', async () => {
    const user = userEvent.setup();
    const libraryUrls: string[] = [];

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ id: 'u1', username: 'alice', role: 'user' }));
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

    await user.click(screen.getByRole('button', { name: 'Manga' }));
    expect(await screen.findByText('Showing 1–1 of 1')).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Previous' })).toBeDisabled();
    expect(screen.getByRole('button', { name: 'Next' })).toBeDisabled();
    expect(libraryUrls.at(-1)).toContain('mediaType=manga');
    expect(libraryUrls.at(-1)).toContain('offset=0');
  });

  it('sends ?q=, ?sort=, and ?instanceId= query parameters to GET /api/v1/library', async () => {
    const user = userEvent.setup();
    const libraryUrls: string[] = [];

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ id: 'a1', username: 'admin', role: 'admin' }));
      }
      if (url.endsWith('/api/v1/instances')) {
        return Response.json({
          items: [
            {
              id: 'jf-1',
              name: 'Main Jellyfin',
              kind: 'jellyfin',
              baseUrl: 'http://jellyfin:8096',
              enabled: true,
              isDefault: true,
              apiKeySet: true,
              webhookSecretSet: false,
            },
          ],
        });
      }
      if (url.includes('/api/v1/library')) {
        libraryUrls.push(url);
        return Response.json({ items: [], total: 0, limit: 100, offset: 0, hasMore: false });
      }
      return Response.json({ ok: true });
    });

    renderWithAuth(<LibraryPage />);
    expect(await screen.findByText('No synced library items')).toBeVisible();

    await user.selectOptions(screen.getByLabelText('Sort library'), 'title_asc');
    await waitFor(() => {
      expect(libraryUrls.at(-1)).toContain('sort=title_asc');
    });

    await user.click(await screen.findByRole('button', { name: 'Server filter' }));
    await user.click(screen.getByRole('option', { name: /Main Jellyfin/i }));
    await waitFor(() => {
      expect(libraryUrls.at(-1)).toContain('instanceId=jf-1');
    });

    await user.type(screen.getByLabelText('Search library'), 'spirited');
    await waitFor(() => {
      expect(libraryUrls.at(-1)).toContain('q=spirited');
    });
  });

  it('keeps pagination controls visible on an empty page when offset > 0 and returns to offset=0 on Previous', async () => {
    const user = userEvent.setup();
    const libraryUrls: string[] = [];

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ id: 'u1', username: 'alice', role: 'user' }));
      }
      if (url.includes('/api/v1/library')) {
        libraryUrls.push(url);
        const parsed = new URL(url, 'http://localhost');
        const offset = Number(parsed.searchParams.get('offset') ?? '0');
        if (offset > 0) {
          return Response.json({ items: [], total: 10, limit: 100, offset, hasMore: false });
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
    expect(screen.getByText('Showing 0–0 of 10')).toBeInTheDocument();
    const prevButton = screen.getByRole('button', { name: 'Previous' });
    expect(prevButton).toBeEnabled();
    expect(screen.getByRole('button', { name: 'Next' })).toBeDisabled();

    await user.click(prevButton);
    expect(await screen.findByText('Showing 1–100 of 101')).toBeInTheDocument();
  });
});

describe('LibraryPage detail modal, Refresh Metadata wording, and playback CTA', () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  it('opens detail modal with Refresh Metadata (not Hydrate), Open in Media Server CTA, and toggles lrcMode', async () => {
    const user = userEvent.setup();
    const actionRequests: Array<{ url: string; body: unknown }> = [];

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ id: 'u1', username: 'alice', role: 'user' }));
      }
      if (url.includes('/lrc') || url.includes('/hydrate')) {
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
              id: 'audio:sample:A-1',
              mediaType: 'audio',
              providerId: 'sample',
              externalId: 'A-1',
              title: 'Voicework 1',
              sourceInstanceName: 'Phonarr',
              lrcMode: 'en-only',
              capabilities: {
                hydrate: true,
                generateSubtitles: true,
                lrcToggle: true,
                extrasGallery: true,
              },
              mediaServerLinks: [
                {
                  label: 'Open in Phonarr',
                  service: 'Phonarr',
                  url: 'https://phonarr.example.com/works/A-1',
                },
              ],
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

    // Card quick-action link exists before opening modal.
    const cardPlayLink = await screen.findByRole('link', { name: 'Open in Media Server' });
    expect(cardPlayLink).toHaveAttribute('href', 'https://phonarr.example.com/works/A-1');

    // Open item detail modal.
    await user.click(screen.getByRole('button', { name: 'Open details for Voicework 1' }));

    const dialog = await screen.findByRole('dialog', { name: 'Voicework 1' });
    expect(dialog).toBeVisible();
    expect(screen.queryByRole('button', { name: /Hydrate/i })).not.toBeInTheDocument();

    const refreshButton = screen.getByRole('button', { name: 'Refresh Metadata' });
    expect(refreshButton).toBeVisible();
    expect(screen.getByRole('button', { name: 'Generate Subs' })).toBeVisible();
    expect(screen.getByRole('button', { name: 'Extras' })).toBeVisible();

    await user.click(refreshButton);
    expect(await screen.findByText('Metadata refresh queued')).toBeVisible();

    await user.click(screen.getByRole('button', { name: 'Switch to Bilingual LRC' }));
    expect(actionRequests).toHaveLength(2);
    expect(actionRequests[0]?.url).toContain('/hydrate');
    expect(actionRequests[1]?.url).toContain('/lrc');
    expect(actionRequests[1]?.body).toEqual({ lrcMode: 'bilingual' });
  });
});
