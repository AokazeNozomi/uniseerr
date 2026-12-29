import { act, fireEvent, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, useNavigate } from 'react-router-dom';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { QueryClientProvider } from '@tanstack/react-query';
import { ToastProvider } from '@uniseerr/arr-ui/primitives';
import { AuthGate } from '../../app/AuthGate';
import { createTestQueryClient, makeAuthStatus, renderWithAuth } from '../../test/renderWithAuth';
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
      if (url.startsWith('/api/v1/requests') && !url.includes('/requests/')) {
        const parsed = new URL(url, 'http://localhost');
        const statusParam = parsed.searchParams.get('status');
        const queryParam = parsed.searchParams.get('q')?.trim().toLowerCase() ?? '';
        const allItems = [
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
        ];
        const items = allItems.filter((item) => {
          const matchesStatus = statusParam
            ? statusParam === 'active'
              ? ['approved', 'queued', 'downloading', 'processing'].includes(item.status)
              : item.status === statusParam
            : true;
          const matchesQuery = queryParam
            ? [item.title, item.providerId, item.externalId]
                .join(' ')
                .toLowerCase()
                .includes(queryParam)
            : true;
          return matchesStatus && matchesQuery;
        });
        return Response.json({
          items,
          total: items.length,
          limit: 100,
          offset: 0,
          hasMore: false,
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

  it('forwards externalIds in Request Again and tracks busy state per request ID', async () => {
    const user = userEvent.setup();
    let resolveFirstApprove!: (response: Response) => void;
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ id: 'a1', username: 'admin', role: 'admin' }));
      }
      if (url.endsWith('/api/v1/instances')) {
        return Response.json({ items: [] });
      }
      if (url.endsWith('/api/v1/requests/req-a/approve') && init?.method === 'POST') {
        return new Promise<Response>((resolve) => {
          resolveFirstApprove = resolve;
        });
      }
      if (url.endsWith('/api/v1/requests') && (!init?.method || init.method === 'GET')) {
        return Response.json({
          items: [
            {
              id: 'req-a',
              mediaType: 'movie',
              providerId: 'tmdb',
              externalId: '11',
              title: 'Pending Alpha',
              status: 'pending',
              createdAt: '2026-01-01T00:00:00Z',
            },
            {
              id: 'req-b',
              mediaType: 'movie',
              providerId: 'tmdb',
              externalId: '22',
              title: 'Pending Beta',
              status: 'pending',
              createdAt: '2026-01-02T00:00:00Z',
            },
            {
              id: 'req-ext',
              mediaType: 'tv',
              providerId: 'tmdb',
              externalId: '33',
              title: 'Failed External Series',
              status: 'failed',
              externalIds: { tmdbId: 33, tvdbId: 9988 },
              createdAt: '2026-01-03T00:00:00Z',
            },
          ],
        });
      }
      return Response.json({ ok: true });
    });

    const { queryClient } = renderWithAuth(<RequestsPage />);
    const invalidateSpy = vi.spyOn(queryClient, 'invalidateQueries');
    expect(await screen.findByText('Pending Alpha')).toBeVisible();

    const approveButtons = screen.getAllByRole('button', { name: 'Approve' });
    expect(approveButtons).toHaveLength(2);
    await user.click(approveButtons[0]!);

    // Only row A is locked; row B stays enabled.
    await waitFor(() => expect(approveButtons[0]).toBeDisabled());
    expect(approveButtons[1]).toBeEnabled();

    resolveFirstApprove(Response.json({ id: 'req-a', status: 'approved' }));
    await waitFor(() => expect(approveButtons[0]).toBeEnabled());
    expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ['requests'] });
    expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ['discover'] });
    expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ['catalog-browse'] });
    expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ['search'] });
    expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ['media-detail'] });
    expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ['auth-status'] });

    // Request Again forwards externalIds.
    await user.click(screen.getByRole('button', { name: 'Request Again' }));
    await waitFor(() => {
      const retryCall = fetchMock.mock.calls.find(
        ([url, init]) => String(url).endsWith('/api/v1/requests') && init?.method === 'POST',
      );
      expect(retryCall).toBeDefined();
      expect(JSON.parse(String(retryCall?.[1]?.body))).toMatchObject({
        externalId: '33',
        externalIds: { tmdbId: 33, tvdbId: 9988 },
      });
    });
  });

  it('syncs status tab and search query with URL search params', async () => {
    const user = userEvent.setup();
    const { QueryClientProvider } = await import('@tanstack/react-query');
    const { ToastProvider } = await import('@uniseerr/arr-ui/primitives');
    const { render } = await import('@testing-library/react');
    const { MemoryRouter, useLocation } = await import('react-router-dom');
    const { AuthGate } = await import('../../app/AuthGate');
    const { createTestQueryClient } = await import('../../test/renderWithAuth');

    function SearchProbe() {
      const location = useLocation();
      return <div data-testid="requests-search">{location.search}</div>;
    }

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'user' }));
      }
      const parsed = new URL(url, 'http://localhost');
      const statusParam = parsed.searchParams.get('status');
      const queryParam = parsed.searchParams.get('q')?.trim().toLowerCase() ?? '';
      const allItems = [
        {
          id: 'req-1',
          mediaType: 'movie',
          providerId: 'tmdb',
          externalId: '1',
          title: 'Active Alpha',
          status: 'downloading',
          createdAt: '2026-01-01T00:00:00Z',
        },
        {
          id: 'req-2',
          mediaType: 'movie',
          providerId: 'tmdb',
          externalId: '2',
          title: 'Pending Beta',
          status: 'pending',
          createdAt: '2026-01-02T00:00:00Z',
        },
      ];
      const items = allItems.filter((item) => {
        const matchesStatus = statusParam
          ? statusParam === 'active'
            ? ['approved', 'queued', 'downloading', 'processing'].includes(item.status)
            : item.status === statusParam
          : true;
        const matchesQuery = queryParam
          ? [item.title, item.providerId, item.externalId]
              .join(' ')
              .toLowerCase()
              .includes(queryParam)
          : true;
        return matchesStatus && matchesQuery;
      });
      return Response.json({
        items,
        total: items.length,
        limit: 100,
        offset: 0,
        hasMore: false,
      });
    });

    render(
      <QueryClientProvider client={createTestQueryClient()}>
        <ToastProvider>
          <MemoryRouter initialEntries={['/requests?status=active&q=Alpha']}>
            <AuthGate>
              <RequestsPage />
              <SearchProbe />
            </AuthGate>
          </MemoryRouter>
        </ToastProvider>
      </QueryClientProvider>,
    );

    expect(await screen.findByText('Active Alpha')).toBeVisible();
    expect(screen.queryByText('Pending Beta')).not.toBeInTheDocument();
    expect(screen.getByRole('tab', { name: /Active/i })).toHaveAttribute('aria-selected', 'true');
    expect(screen.getByLabelText('Filter requests')).toHaveValue('Alpha');

    await user.click(screen.getByRole('button', { name: 'Clear request search' }));
    await user.click(screen.getByRole('tab', { name: /Pending/i }));
    await waitFor(() => {
      expect(screen.getByTestId('requests-search')).toHaveTextContent('?status=pending');
    });
    expect(screen.getByText('Pending Beta')).toBeVisible();
  });

  it('paginates with Previous/Next controls using limit/offset and resets to page 1 on status change', async () => {
    const user = userEvent.setup();
    const requestedUrls: string[] = [];
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = String(input);
      requestedUrls.push(url);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'user' }));
      }
      if (url.includes('/api/v1/requests')) {
        const parsed = new URL(url, 'http://localhost');
        const offset = Number(parsed.searchParams.get('offset') ?? '0');
        const status = parsed.searchParams.get('status');
        if (status === 'active') {
          return Response.json({
            items: [
              {
                id: 'req-act-1',
                mediaType: 'movie',
                providerId: 'tmdb',
                externalId: 'a1',
                title: 'Active Server Filtered',
                status: 'downloading',
                createdAt: '2026-01-01T00:00:00Z',
              },
            ],
            total: 1,
            limit: 100,
            offset: 0,
            hasMore: false,
          });
        }
        if (offset === 100) {
          return Response.json({
            items: [
              {
                id: 'req-p2',
                mediaType: 'movie',
                providerId: 'tmdb',
                externalId: '101',
                title: 'Page Two Request',
                status: 'available',
                createdAt: '2026-01-01T00:00:00Z',
              },
            ],
            total: 101,
            limit: 100,
            offset: 100,
            hasMore: false,
          });
        }
        return Response.json({
          items: [
            {
              id: 'req-p1',
              mediaType: 'movie',
              providerId: 'tmdb',
              externalId: '1',
              title: 'Page One Request',
              status: 'available',
              createdAt: '2026-01-02T00:00:00Z',
            },
          ],
          total: 101,
          limit: 100,
          offset: 0,
          hasMore: true,
        });
      }
      return Response.json({ items: [] });
    });

    renderWithAuth(<RequestsPage />);
    expect(await screen.findByText('Page One Request')).toBeVisible();
    expect(screen.getByText(/Showing 1–1 of 101/i)).toBeVisible();
    expect(screen.getByRole('button', { name: 'Previous' })).toBeDisabled();

    await user.click(screen.getByRole('button', { name: 'Next' }));
    expect(await screen.findByText('Page Two Request')).toBeVisible();
    expect(requestedUrls.some((url) => url.includes('offset=100'))).toBe(true);
    expect(screen.getByRole('button', { name: 'Next' })).toBeDisabled();

    await user.click(screen.getByRole('tab', { name: /Active/i }));
    expect(await screen.findByText('Active Server Filtered')).toBeVisible();
    expect(
      requestedUrls.some(
        (url) => url.includes('/api/v1/requests?status=active') && !url.includes('offset=100'),
      ),
    ).toBe(true);
  });

  it('sends server-side q parameter without page-local filtering and resets page to 1 when search changes', async () => {
    const user = userEvent.setup();
    const { QueryClientProvider } = await import('@tanstack/react-query');
    const { ToastProvider } = await import('@uniseerr/arr-ui/primitives');
    const { render } = await import('@testing-library/react');
    const { MemoryRouter, useLocation } = await import('react-router-dom');
    const { AuthGate } = await import('../../app/AuthGate');
    const { createTestQueryClient } = await import('../../test/renderWithAuth');

    function SearchProbe() {
      const location = useLocation();
      return <div data-testid="requests-search">{location.search}</div>;
    }

    const requestedUrls: string[] = [];
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = String(input);
      requestedUrls.push(url);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'user' }));
      }
      if (url.includes('/api/v1/requests')) {
        const parsed = new URL(url, 'http://localhost');
        const q = parsed.searchParams.get('q');
        const offset = Number(parsed.searchParams.get('offset') ?? '0');
        if (q === 'Needle') {
          return Response.json({
            items: [
              {
                id: 'req-server-match',
                mediaType: 'movie',
                providerId: 'tmdb',
                externalId: '999',
                title: 'Server Matched Result',
                status: 'available',
                createdAt: '2026-01-03T00:00:00Z',
              },
            ],
            total: 1,
            limit: 100,
            offset,
            hasMore: false,
          });
        }
        if (offset === 100) {
          return Response.json({
            items: [
              {
                id: 'req-p2',
                mediaType: 'movie',
                providerId: 'tmdb',
                externalId: '101',
                title: 'Page Two Request',
                status: 'available',
                createdAt: '2026-01-01T00:00:00Z',
              },
            ],
            total: 101,
            limit: 100,
            offset: 100,
            hasMore: false,
          });
        }
        return Response.json({
          items: [
            {
              id: 'req-p1',
              mediaType: 'movie',
              providerId: 'tmdb',
              externalId: '1',
              title: 'Page One Request',
              status: 'available',
              createdAt: '2026-01-02T00:00:00Z',
            },
          ],
          total: 101,
          limit: 100,
          offset: 0,
          hasMore: true,
        });
      }
      return Response.json({ items: [] });
    });

    render(
      <QueryClientProvider client={createTestQueryClient()}>
        <ToastProvider>
          <MemoryRouter initialEntries={['/requests?page=2']}>
            <AuthGate>
              <RequestsPage />
              <SearchProbe />
            </AuthGate>
          </MemoryRouter>
        </ToastProvider>
      </QueryClientProvider>,
    );

    expect(await screen.findByText('Page Two Request')).toBeVisible();
    await user.type(screen.getByLabelText('Filter requests'), 'Needle');

    // Displays server-returned row directly even though its fields do not contain "Needle".
    expect(await screen.findByText('Server Matched Result')).toBeVisible();
    await waitFor(() => {
      expect(screen.getByTestId('requests-search')).toHaveTextContent('?q=Needle');
    });
    expect(
      requestedUrls.some(
        (url) => url.includes('/api/v1/requests?q=Needle') && !url.includes('offset=100'),
      ),
    ).toBe(true);
    expect(requestedUrls.some((url) => url.includes('q=Needle') && url.includes('offset=100'))).toBe(
      false,
    );
  });

  it('never dispatches a fetch for the old q when clearing then retyping within 150ms', async () => {
    const requestedUrls: string[] = [];
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'user' }));
      }
      if (url.includes('/api/v1/requests')) {
        requestedUrls.push(url);
        const parsed = new URL(url, 'http://localhost');
        const q = parsed.searchParams.get('q');
        return Response.json({
          items: [
            {
              id: q ? `req-${q}` : 'req-all',
              mediaType: 'movie',
              providerId: 'tmdb',
              externalId: '1',
              title: q ? `Match ${q}` : 'All Requests',
              status: 'available',
              createdAt: '2026-01-01T00:00:00Z',
            },
          ],
          total: 1,
          limit: 100,
          offset: 0,
          hasMore: false,
        });
      }
      return Response.json({ items: [] });
    });

    render(
      <QueryClientProvider client={createTestQueryClient()}>
        <ToastProvider>
          <MemoryRouter initialEntries={['/requests?q=Old']}>
            <AuthGate>
              <RequestsPage />
            </AuthGate>
          </MemoryRouter>
        </ToastProvider>
      </QueryClientProvider>,
    );

    expect(await screen.findByText('Match Old')).toBeVisible();
    requestedUrls.length = 0;

    const input = screen.getByLabelText('Filter requests');
    fireEvent.change(input, { target: { value: '' } });
    fireEvent.change(input, { target: { value: 'New' } });

    expect(await screen.findByText('Match New')).toBeVisible();
    expect(requestedUrls.some((url) => url.includes('q=Old'))).toBe(false);
    expect(requestedUrls.some((url) => !url.includes('q='))).toBe(false);
    expect(requestedUrls.some((url) => url.includes('q=New'))).toBe(true);
  });

  it('fetches the new q immediately on Back/Forward URL change with zero transient fetch for the old q', async () => {
    let nav!: ReturnType<typeof useNavigate>;
    function NavProbe() {
      nav = useNavigate();
      return null;
    }

    const requestedUrls: string[] = [];
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'user' }));
      }
      if (url.includes('/api/v1/requests')) {
        requestedUrls.push(url);
        const parsed = new URL(url, 'http://localhost');
        const q = parsed.searchParams.get('q') ?? 'none';
        return Response.json({
          items: [
            {
              id: `req-${q}`,
              mediaType: 'movie',
              providerId: 'tmdb',
              externalId: '1',
              title: `Match ${q}`,
              status: 'available',
              createdAt: '2026-01-01T00:00:00Z',
            },
          ],
          total: 1,
          limit: 100,
          offset: 0,
          hasMore: false,
        });
      }
      return Response.json({ items: [] });
    });

    render(
      <QueryClientProvider client={createTestQueryClient()}>
        <ToastProvider>
          <MemoryRouter initialEntries={['/requests?q=First&page=2']}>
            <AuthGate>
              <RequestsPage />
              <NavProbe />
            </AuthGate>
          </MemoryRouter>
        </ToastProvider>
      </QueryClientProvider>,
    );

    expect(await screen.findByText('Match First')).toBeVisible();
    requestedUrls.length = 0;

    act(() => {
      nav('/requests?q=Second');
    });

    expect(await screen.findByText('Match Second')).toBeVisible();
    expect(requestedUrls.some((url) => url.includes('q=First'))).toBe(false);
    expect(requestedUrls[0]).toContain('q=Second');
  });

  it('displays and preserves unavailable or deleted targetInstanceId in EditRequestModal', async () => {
    const user = userEvent.setup();
    const patchBodies: Array<Record<string, unknown>> = [];

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ id: 'a1', username: 'admin', role: 'admin' }));
      }
      if (url.endsWith('/api/v1/instances')) {
        return Response.json({
          items: [
            {
              id: 'rad-active',
              name: 'Radarr Active',
              kind: 'radarr',
              baseUrl: 'http://radarr:7878',
              enabled: true,
              isDefault: true,
              apiKeySet: true,
              webhookSecretSet: false,
            },
            {
              id: 'rad-disabled',
              name: 'Legacy Radarr',
              kind: 'radarr',
              baseUrl: 'http://radarr-old:7878',
              enabled: false,
              isDefault: false,
              apiKeySet: true,
              webhookSecretSet: false,
            },
          ],
        });
      }
      if (url.includes('/api/v1/requests/') && init?.method === 'PATCH') {
        patchBodies.push(JSON.parse(String(init.body)) as Record<string, unknown>);
        return Response.json({ ok: true });
      }
      if (url.endsWith('/api/v1/requests')) {
        return Response.json({
          items: [
            {
              id: 'req-disabled-target',
              mediaType: 'movie',
              providerId: 'tmdb',
              externalId: '901',
              title: 'Disabled Target Film',
              status: 'pending',
              targetInstanceId: 'rad-disabled',
              createdAt: '2026-01-01T00:00:00Z',
            },
            {
              id: 'req-missing-target',
              mediaType: 'movie',
              providerId: 'tmdb',
              externalId: '902',
              title: 'Deleted Target Film',
              status: 'pending',
              targetInstanceId: 'rad-deleted-99',
              createdAt: '2026-01-02T00:00:00Z',
            },
          ],
        });
      }
      return Response.json({ ok: true });
    });

    renderWithAuth(<RequestsPage />);
    expect(await screen.findByText('Disabled Target Film')).toBeVisible();

    const editButtons = screen.getAllByRole('button', { name: 'Edit' });
    await user.click(editButtons[0]!);
    const disabledSelect = screen.getByLabelText('Target Instance');
    expect(disabledSelect).toHaveValue('rad-disabled');
    expect(screen.getByRole('option', { name: 'Legacy Radarr (radarr, unavailable)' })).toBeInTheDocument();
    await user.click(screen.getByRole('button', { name: 'Save Changes' }));
    await waitFor(() => expect(patchBodies).toHaveLength(1));
    expect(patchBodies[0]).toMatchObject({ targetInstanceId: 'rad-disabled' });

    await user.click(screen.getAllByRole('button', { name: 'Edit' })[1]!);
    const missingSelect = screen.getByLabelText('Target Instance');
    expect(missingSelect).toHaveValue('rad-deleted-99');
    expect(screen.getByRole('option', { name: 'rad-deleted-99 (unavailable)' })).toBeInTheDocument();
    await user.click(screen.getByRole('button', { name: 'Save Changes' }));
    await waitFor(() => expect(patchBodies).toHaveLength(2));
    expect(patchBodies[1]).toMatchObject({ targetInstanceId: 'rad-deleted-99' });
  });

  it('surfaces non-ApiError Error messages in toast on request mutation failure', async () => {
    const user = userEvent.setup();
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ id: 'a1', username: 'admin', role: 'admin' }));
      }
      if (url.endsWith('/api/v1/instances')) {
        return Response.json({ items: [] });
      }
      if (url.endsWith('/api/v1/requests/req-err/approve') && init?.method === 'POST') {
        throw new Error('Network connection reset');
      }
      if (url.endsWith('/api/v1/requests')) {
        return Response.json({
          items: [
            {
              id: 'req-err',
              mediaType: 'movie',
              providerId: 'tmdb',
              externalId: '777',
              title: 'Failing Approve Film',
              status: 'pending',
              createdAt: '2026-01-01T00:00:00Z',
            },
          ],
        });
      }
      return Response.json({ ok: true });
    });

    renderWithAuth(<RequestsPage />);
    expect(await screen.findByText('Failing Approve Film')).toBeVisible();
    await user.click(screen.getByRole('button', { name: 'Approve' }));

    expect(await screen.findByText('Network connection reset')).toBeVisible();
  });

  it('preserves trailing space in search input after debounced trimmed URL sync', async () => {
    const user = userEvent.setup();
    const { useLocation } = await import('react-router-dom');

    function SearchProbe() {
      const location = useLocation();
      return <div data-testid="requests-search">{location.search}</div>;
    }

    const requestedQueries: Array<string | null> = [];
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'user' }));
      }
      if (url.includes('/api/v1/requests')) {
        const parsed = new URL(url, 'http://localhost');
        requestedQueries.push(parsed.searchParams.get('q'));
        return Response.json({
          items: [
            {
              id: 'req-star',
              mediaType: 'movie',
              providerId: 'tmdb',
              externalId: '1',
              title: 'Star Wars',
              status: 'available',
              createdAt: '2026-01-01T00:00:00Z',
            },
          ],
          total: 1,
          limit: 100,
          offset: 0,
          hasMore: false,
        });
      }
      return Response.json({ items: [] });
    });

    render(
      <QueryClientProvider client={createTestQueryClient()}>
        <ToastProvider>
          <MemoryRouter initialEntries={['/requests']}>
            <AuthGate>
              <RequestsPage />
              <SearchProbe />
            </AuthGate>
          </MemoryRouter>
        </ToastProvider>
      </QueryClientProvider>,
    );

    expect(await screen.findByText('Star Wars')).toBeVisible();
    const input = screen.getByLabelText('Filter requests');
    await user.type(input, 'Star ');

    await waitFor(() => {
      expect(screen.getByTestId('requests-search')).toHaveTextContent('?q=Star');
    });
    expect(input).toHaveValue('Star ');

    await user.type(input, 'Wars');
    expect(input).toHaveValue('Star Wars');
    await waitFor(() => {
      expect(requestedQueries).toContain('Star Wars');
    });
  });
});
