import { screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { makeAuthStatus, renderWithAuth } from '../../test/renderWithAuth';
import { RequestsPage } from './RequestsPage';

describe('RequestsPage', () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  it('allows admin to approve with targetInstanceId picker, hides Cancel on terminal rows, and offers Request Again on failed/declined', async () => {
    const user = userEvent.setup();
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ id: 'a1', username: 'admin', role: 'admin' }));
      }
      if (url.endsWith('/api/v1/instances')) {
        return Response.json({
          items: [
            {
              id: 'rad-1',
              name: 'Radarr HD',
              kind: 'radarr',
              baseUrl: 'http://radarr-hd:7878',
              enabled: true,
              isDefault: true,
              apiKeySet: true,
              webhookSecretSet: false,
            },
            {
              id: 'rad-4k',
              name: 'Radarr 4K',
              kind: 'radarr',
              baseUrl: 'http://radarr-4k:7878',
              enabled: true,
              isDefault: false,
              apiKeySet: true,
              webhookSecretSet: false,
            },
          ],
        });
      }
      if (url.endsWith('/api/v1/requests')) {
        return Response.json({
          items: [
            {
              id: 'req-pending',
              mediaType: 'movie',
              providerId: 'tmdb',
              externalId: '100',
              title: 'Pending Movie',
              status: 'pending',
              note: 'Prefer remux release',
              createdAt: '2026-01-01T12:00:00Z',
            },
            {
              id: 'req-active',
              mediaType: 'tv',
              providerId: 'tmdb',
              externalId: '150',
              title: 'Downloading Show',
              status: 'downloading',
              progress: 45,
              createdAt: '2026-01-02T12:00:00Z',
            },
            {
              id: 'req-done',
              mediaType: 'anime',
              providerId: 'anilist',
              externalId: '200',
              title: 'Completed Anime',
              status: 'available',
              createdAt: '2026-01-03T12:00:00Z',
            },
            {
              id: 'req-failed',
              mediaType: 'manga',
              providerId: 'anilist',
              externalId: '300',
              title: 'Failed Manga',
              sourceUrl: 'https://catalog.example.com/manga/300',
              translate: true,
              status: 'failed',
              isAdult: false,
              createdAt: '2026-01-04T12:00:00Z',
            },
          ],
        });
      }
      return Response.json({ ok: true });
    });

    renderWithAuth(<RequestsPage />);

    expect(await screen.findByText('Pending Movie')).toBeVisible();
    expect(screen.getByText('Prefer remux release')).toBeVisible();
    expect(screen.getAllByText('Translation')).toHaveLength(1);
    expect(screen.getByRole('link', { name: 'Pending Movie' })).toHaveAttribute(
      'href',
      '/media/movie/tmdb/100',
    );

    // Only non-terminal requests (pending + downloading) show Cancel.
    const cancelButtons = screen.getAllByRole('button', { name: 'Cancel' });
    expect(cancelButtons).toHaveLength(2);

    // Pick a specific Radarr instance before approving.
    await user.click(screen.getByRole('button', { name: 'Target instance for Pending Movie' }));
    await user.click(screen.getByRole('option', { name: /Radarr 4K/i }));
    await user.click(screen.getByRole('button', { name: 'Approve' }));
    await waitFor(() => {
      expect(
        fetchMock.mock.calls.some(
          ([url, init]) =>
            String(url).endsWith('/api/v1/requests/req-pending/approve') &&
            init?.method === 'POST' &&
            String(init.body) === JSON.stringify({ targetInstanceId: 'rad-4k' }),
        ),
      ).toBe(true);
    });

    // Request Again submits a fresh POST /api/v1/requests preserving sourceUrl and translate.
    await user.click(screen.getByRole('button', { name: 'Request Again' }));
    await waitFor(() => {
      const retryCall = fetchMock.mock.calls.find(
        ([url, init]) =>
          String(url).endsWith('/api/v1/requests') &&
          init?.method === 'POST',
      );
      expect(retryCall).toBeDefined();
      expect(JSON.parse(String(retryCall?.[1]?.body))).toMatchObject({
        externalId: '300',
        sourceUrl: 'https://catalog.example.com/manga/300',
        translate: true,
      });
    });

    // Status tab filters correctly.
    await user.click(screen.getByRole('tab', { name: /Active/i }));
    expect(screen.getByText('Downloading Show')).toBeVisible();
    expect(screen.queryByText('Completed Anime')).not.toBeInTheDocument();

    // Debounced search narrows rows cleanly.
    await user.click(screen.getByRole('tab', { name: /All/i }));
    await user.type(screen.getByLabelText('Filter requests'), 'Completed');
    await waitFor(() => {
      expect(screen.getByText('Completed Anime')).toBeVisible();
      expect(screen.queryByText('Pending Movie')).not.toBeInTheDocument();
    });
  });

  it('sends empty JSON object on Approve when no targetInstanceId is selected', async () => {
    const user = userEvent.setup();
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ id: 'a1', username: 'admin', role: 'admin' }));
      }
      if (url.endsWith('/api/v1/instances')) {
        return Response.json({ items: [] });
      }
      if (url.endsWith('/api/v1/requests')) {
        return Response.json({
          items: [
            {
              id: 'req-1',
              mediaType: 'movie',
              providerId: 'tmdb',
              externalId: '101',
              title: 'Solo Movie',
              status: 'pending',
              createdAt: '2026-01-01T00:00:00Z',
            },
          ],
        });
      }
      return Response.json({ ok: true });
    });

    renderWithAuth(<RequestsPage />);
    expect(await screen.findByText('Solo Movie')).toBeVisible();
    await user.click(screen.getByRole('button', { name: 'Approve' }));
    await waitFor(() => {
      expect(
        fetchMock.mock.calls.some(
          ([url, init]) =>
            String(url).endsWith('/api/v1/requests/req-1/approve') &&
            init?.method === 'POST' &&
            init?.body === '{}',
        ),
      ).toBe(true);
    });
  });

  it('shows an error state with retry when loading requests fails', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ id: 'u1', username: 'member', quotaLimit: 5 }));
      }
      return Response.json(
        { error: { code: 'upstream_error', message: 'Backend unreachable' } },
        { status: 502 },
      );
    });

    renderWithAuth(<RequestsPage />);

    expect(await screen.findByRole('alert')).toHaveTextContent('Backend unreachable');
    expect(screen.getByRole('button', { name: 'Retry' })).toBeVisible();
  });

  it('shows 4K badge, amber message banner with admin Dispatch for stranded approved requests, Scryer movie/tv/anime matching, and rose error banner on failed', async () => {
    const user = userEvent.setup();
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ id: 'a1', username: 'admin', role: 'admin' }));
      }
      if (url.endsWith('/api/v1/instances')) {
        return Response.json({
          items: [
            {
              id: 'scryer-1',
              name: 'Scryer All',
              kind: 'scryer',
              baseUrl: 'http://scryer:8080',
              enabled: true,
              isDefault: true,
              apiKeySet: true,
              webhookSecretSet: false,
            },
            {
              id: 'radarr-1',
              name: 'Radarr HD',
              kind: 'radarr',
              baseUrl: 'http://radarr:7878',
              enabled: true,
              isDefault: false,
              apiKeySet: true,
              webhookSecretSet: false,
            },
          ],
        });
      }
      if (url.endsWith('/api/v1/requests')) {
        return Response.json({
          items: [
            {
              id: 'req-stranded',
              mediaType: 'movie',
              providerId: 'tmdb',
              externalId: '500',
              title: 'Stranded 4K Film',
              status: 'approved',
              is4k: true,
              message: 'No enabled matching service instance is configured.',
              createdAt: '2026-01-01T00:00:00Z',
            },
            {
              id: 'req-err',
              mediaType: 'anime',
              providerId: 'anilist',
              externalId: '600',
              title: 'Errored Anime',
              status: 'failed',
              error: 'Upstream 500 from Scryer',
              createdAt: '2026-01-02T00:00:00Z',
            },
          ],
        });
      }
      return Response.json({ ok: true });
    });

    renderWithAuth(<RequestsPage />);

    expect(await screen.findByText('Stranded 4K Film')).toBeVisible();
    expect(screen.getByText('4K')).toBeVisible();
    expect(screen.getByText('No enabled matching service instance is configured.')).toBeVisible();
    expect(screen.getByRole('link', { name: /Configure instances/i })).toHaveAttribute(
      'href',
      '/settings/instances',
    );
    expect(screen.getByText('Upstream 500 from Scryer')).toBeVisible();

    // Scryer matches movies alongside Radarr, so target picker has 2+ options.
    await user.click(screen.getByRole('button', { name: 'Target instance for Stranded 4K Film' }));
    await user.click(screen.getByRole('option', { name: /Scryer All/i }));
    await user.click(screen.getByRole('button', { name: 'Dispatch' }));
    await waitFor(() => {
      expect(
        fetchMock.mock.calls.some(
          ([url, init]) =>
            String(url).endsWith('/api/v1/requests/req-stranded/dispatch') &&
            init?.method === 'POST' &&
            String(init.body) === JSON.stringify({ targetInstanceId: 'scryer-1' }),
        ),
      ).toBe(true);
    });
  });

  it('supports Request Translation, admin Edit modal PATCH, and admin Delete confirmation on terminal rows', async () => {
    const user = userEvent.setup();
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ id: 'a1', username: 'admin', role: 'admin' }));
      }
      if (url.endsWith('/api/v1/instances')) {
        return Response.json({
          items: [
            {
              id: 'rad-1',
              name: 'Radarr HD',
              kind: 'radarr',
              baseUrl: 'http://radarr:7878',
              enabled: true,
              isDefault: true,
              apiKeySet: true,
              webhookSecretSet: false,
            },
          ],
        });
      }
      if (url.endsWith('/api/v1/requests')) {
        return Response.json({
          items: [
            {
              id: 'req-edit',
              mediaType: 'movie',
              providerId: 'tmdb',
              externalId: '801',
              title: 'Editable Pending Film',
              status: 'pending',
              translate: false,
              requestedBy: 'u1',
              note: 'Initial note',
              createdAt: '2026-01-01T00:00:00Z',
            },
            {
              id: 'req-avail',
              mediaType: 'movie',
              providerId: 'tmdb',
              externalId: '802',
              title: 'Available Untranslated Film',
              status: 'available',
              translate: false,
              requestedBy: 'u2',
              createdAt: '2026-01-02T00:00:00Z',
            },
          ],
        });
      }
      return Response.json({ ok: true });
    });

    renderWithAuth(<RequestsPage />);
    expect(await screen.findByText('Editable Pending Film')).toBeVisible();

    // Request Translation buttons visible on both untranslated rows for admin.
    const translateButtons = screen.getAllByRole('button', { name: 'Request Translation' });
    expect(translateButtons).toHaveLength(2);
    await user.click(translateButtons[1]!);
    await waitFor(() => {
      expect(
        fetchMock.mock.calls.some(
          ([url, init]) =>
            String(url).endsWith('/api/v1/requests/req-avail/translate') &&
            init?.method === 'POST',
        ),
      ).toBe(true);
    });

    // Admin Edit modal on pending request sends PATCH.
    await user.click(screen.getByRole('button', { name: 'Edit' }));
    const noteInput = screen.getByLabelText('Note');
    await user.clear(noteInput);
    await user.type(noteInput, 'Updated note');
    await user.click(screen.getByRole('button', { name: 'Save Changes' }));
    await waitFor(() => {
      const patchCall = fetchMock.mock.calls.find(
        ([url, init]) =>
          String(url).endsWith('/api/v1/requests/req-edit') && init?.method === 'PATCH',
      );
      expect(patchCall).toBeDefined();
      expect(JSON.parse(String(patchCall?.[1]?.body))).toMatchObject({
        note: 'Updated note',
      });
    });

    // Admin Delete with confirmation on terminal available row sends DELETE.
    await user.click(screen.getByRole('button', { name: 'Delete' }));
    await user.click(screen.getByRole('button', { name: 'Confirm Delete' }));
    await waitFor(() => {
      expect(
        fetchMock.mock.calls.some(
          ([url, init]) =>
            String(url).endsWith('/api/v1/requests/req-avail') && init?.method === 'DELETE',
        ),
      ).toBe(true);
    });
  });

  it('preserves is4k, monitorType, and seasons when clicking Request Again on a failed request', async () => {
    const user = userEvent.setup();
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ id: 'u1', username: 'member', role: 'user' }));
      }
      if (url.endsWith('/api/v1/requests')) {
        return Response.json({
          items: [
            {
              id: 'req-retry-4k',
              mediaType: 'tv',
              providerId: 'tmdb',
              externalId: '420',
              title: 'Failed 4K Series',
              status: 'failed',
              is4k: true,
              monitorType: 'specific_seasons',
              seasons: [1, 3],
              createdAt: '2026-01-05T12:00:00Z',
            },
          ],
        });
      }
      return Response.json({ ok: true });
    });

    renderWithAuth(<RequestsPage />);
    expect(await screen.findByText('Failed 4K Series')).toBeVisible();
    await user.click(screen.getByRole('button', { name: 'Request Again' }));
    await waitFor(() => {
      const retryCall = fetchMock.mock.calls.find(
        ([url, init]) =>
          String(url).endsWith('/api/v1/requests') && init?.method === 'POST',
      );
      expect(retryCall).toBeDefined();
      expect(JSON.parse(String(retryCall?.[1]?.body))).toMatchObject({
        mediaType: 'tv',
        providerId: 'tmdb',
        externalId: '420',
        is4k: true,
        monitorType: 'specific_seasons',
        seasons: [1, 3],
      });
    });
  });
});
