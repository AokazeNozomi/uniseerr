import { act, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, useNavigate } from 'react-router-dom';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { QueryClientProvider } from '@tanstack/react-query';
import { ToastProvider } from '@uniseerr/arr-ui/primitives';
import { AuthGate } from '../../app/AuthGate';
import { createTestQueryClient, makeAuthStatus, renderWithAuth } from '../../test/renderWithAuth';
import { IssuesPage } from './IssuesPage';

describe('IssuesPage', () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  it('renders tabs, sends server-side status/type filters, posts comments, and removes deleted issue detail from cache', async () => {
    const user = userEvent.setup();
    const allIssues = [
      {
        id: '10',
        mediaType: 'tv',
        providerId: 'tmdb',
        externalId: '94605',
        title: 'Arcane',
        isAdult: false,
        issueType: 'subtitles',
        status: 'open',
        problemSeason: 1,
        problemEpisode: 3,
        createdByUserId: 'u1',
        createdByUsername: 'alice',
        commentCount: 1,
        createdAt: '2026-12-29T10:00:00Z',
        updatedAt: '2026-12-29T10:00:00Z',
      },
      {
        id: '11',
        mediaType: 'manga',
        providerId: 'anilist',
        externalId: '999',
        title: 'Adult Comic',
        isAdult: true,
        issueType: 'video',
        status: 'resolved',
        createdByUserId: 'u2',
        createdByUsername: 'bob',
        resolvedByUserId: 'a1',
        resolvedByUsername: 'admin',
        commentCount: 2,
        createdAt: '2026-12-28T10:00:00Z',
        updatedAt: '2026-12-28T12:00:00Z',
        resolvedAt: '2026-12-28T12:00:00Z',
      },
    ];
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      const method = init?.method ?? 'GET';
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(
          makeAuthStatus({ id: 'a1', username: 'admin', role: 'admin', allowAdult: true }),
        );
      }
      if (url.startsWith('/api/v1/issues') && !url.includes('/issues/') && method === 'GET') {
        const parsed = new URL(url, 'http://localhost');
        const statusParam = parsed.searchParams.get('status');
        const typeParam = parsed.searchParams.get('issueType');
        const filtered = allIssues.filter(
          (item) =>
            (!statusParam || item.status === statusParam) &&
            (!typeParam || item.issueType === typeParam),
        );
        return Response.json({ items: filtered });
      }
      if (url.endsWith('/api/v1/issues/10') && method === 'GET') {
        return Response.json({
          id: '10',
          mediaType: 'tv',
          providerId: 'tmdb',
          externalId: '94605',
          title: 'Arcane',
          isAdult: false,
          issueType: 'subtitles',
          status: 'open',
          problemSeason: 1,
          problemEpisode: 3,
          createdByUserId: 'u1',
          createdByUsername: 'alice',
          commentCount: 1,
          comments: [
            {
              id: 'c1',
              issueId: '10',
              userId: 'u1',
              username: 'alice',
              displayName: 'Alice',
              message: 'Subtitles are out of sync.',
              createdAt: '2026-12-29T10:00:00Z',
            },
          ],
          createdAt: '2026-12-29T10:00:00Z',
          updatedAt: '2026-12-29T10:00:00Z',
        });
      }
      if (url.endsWith('/api/v1/issues/10/comments') && method === 'POST') {
        return Response.json(
          {
            id: 'c2',
            issueId: '10',
            userId: 'a1',
            username: 'admin',
            displayName: 'Admin',
            message: 'Fixed timing.',
            createdAt: '2026-12-29T11:00:00Z',
          },
          { status: 201 },
        );
      }
      if (url.endsWith('/api/v1/issues/10/status') && method === 'POST') {
        return Response.json({ status: 'resolved' });
      }
      if (url.endsWith('/api/v1/issues/11/status') && method === 'POST') {
        return Response.json({ status: 'open' });
      }
      if (url.endsWith('/api/v1/issues/11') && method === 'DELETE') {
        return new Response(null, { status: 204 });
      }
      return Response.json({ ok: true });
    });

    const { queryClient } = renderWithAuth(<IssuesPage />);
    queryClient.setQueryData(['issue', '11'], { id: '11', title: 'Adult Comic', comments: [] });

    expect(await screen.findByText('Arcane')).toBeVisible();
    expect(screen.getByText('Adult Comic')).toBeVisible();
    expect(screen.getByText('18+')).toBeVisible();
    expect(screen.getByText('S1 E3')).toBeVisible();
    expect(screen.getByRole('link', { name: 'Arcane' })).toHaveAttribute(
      'href',
      '/media/tv/tmdb/94605',
    );

    // Filter tabs send server-side status params
    await user.click(screen.getByRole('tab', { name: /Open/i }));
    await waitFor(() => {
      expect(screen.getByText('Arcane')).toBeVisible();
      expect(screen.queryByText('Adult Comic')).not.toBeInTheDocument();
    });
    expect(fetchMock.mock.calls.some(([url]) => String(url).includes('/api/v1/issues?status=open'))).toBe(true);

    await user.click(screen.getByRole('tab', { name: /Resolved/i }));
    await waitFor(() => {
      expect(screen.getByText('Adult Comic')).toBeVisible();
      expect(screen.queryByText('Arcane')).not.toBeInTheDocument();
    });
    expect(fetchMock.mock.calls.some(([url]) => String(url).includes('/api/v1/issues?status=resolved'))).toBe(true);

    // Filter by issue type sends server-side issueType param
    await user.click(screen.getByRole('tab', { name: /All/i }));
    await user.click(screen.getByRole('button', { name: 'Subtitles' }));
    await waitFor(() => {
      expect(screen.getByText('Arcane')).toBeVisible();
      expect(screen.queryByText('Adult Comic')).not.toBeInTheDocument();
    });
    expect(
      fetchMock.mock.calls.some(([url]) => String(url).includes('/api/v1/issues?issueType=subtitles')),
    ).toBe(true);
    await user.click(screen.getByRole('button', { name: 'All types' }));
    await screen.findByText('Adult Comic');

    // Open comment thread and post reply
    await user.click(screen.getByRole('button', { name: /Comments.*1/i }));
    const dialog = await screen.findByRole('dialog', { name: /Arcane/i });
    expect(await within(dialog).findByText('Subtitles are out of sync.')).toBeVisible();

    await user.type(within(dialog).getByLabelText('Reply'), 'Fixed timing.');
    await user.click(within(dialog).getByRole('button', { name: 'Post Comment' }));
    await waitFor(() => {
      expect(
        fetchMock.mock.calls.some(
          ([url, init]) =>
            String(url).endsWith('/api/v1/issues/10/comments') &&
            init?.method === 'POST' &&
            String(init.body) === JSON.stringify({ message: 'Fixed timing.' }),
        ),
      ).toBe(true);
    });
    await user.click(within(dialog).getByRole('button', { name: 'Close modal' }));

    // Admin resolve, reopen, and confirmed delete
    await user.click(screen.getByRole('button', { name: 'Resolve' }));
    await waitFor(() => {
      expect(
        fetchMock.mock.calls.some(
          ([url, init]) =>
            String(url).endsWith('/api/v1/issues/10/status') &&
            init?.method === 'POST' &&
            String(init.body) === JSON.stringify({ status: 'resolved' }),
        ),
      ).toBe(true);
    });

    await user.click(screen.getByRole('button', { name: 'Reopen' }));
    await waitFor(() => {
      expect(
        fetchMock.mock.calls.some(
          ([url, init]) =>
            String(url).endsWith('/api/v1/issues/11/status') &&
            init?.method === 'POST' &&
            String(init.body) === JSON.stringify({ status: 'open' }),
        ),
      ).toBe(true);
    });

    const deleteButtons = screen.getAllByRole('button', { name: 'Delete' });
    await user.click(deleteButtons[1]);
    const confirmDialog = await screen.findByRole('dialog', { name: /Delete issue/i });
    await user.click(within(confirmDialog).getByRole('button', { name: 'Delete' }));
    await waitFor(() => {
      expect(
        fetchMock.mock.calls.some(
          ([url, init]) =>
            String(url).endsWith('/api/v1/issues/11') && init?.method === 'DELETE',
        ),
      ).toBe(true);
      expect(queryClient.getQueryData(['issue', '11'])).toBeUndefined();
    });
  });

  it('hides admin actions and 18+ badge from non-admin SFW user', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(
          makeAuthStatus({ id: 'u1', username: 'member', role: 'user', allowAdult: false }),
        );
      }
      if (url.endsWith('/api/v1/issues')) {
        return Response.json({
          items: [
            {
              id: '20',
              mediaType: 'movie',
              providerId: 'tmdb',
              externalId: '550',
              title: 'Sample Film',
              isAdult: true,
              issueType: 'audio',
              status: 'open',
              createdByUserId: 'u1',
              createdByUsername: 'member',
              commentCount: 1,
              createdAt: '2026-12-29T10:00:00Z',
              updatedAt: '2026-12-29T10:00:00Z',
            },
          ],
        });
      }
      return Response.json({ ok: true });
    });

    renderWithAuth(<IssuesPage />);

    expect(await screen.findByText('Sample Film')).toBeVisible();
    expect(screen.queryByRole('button', { name: 'Resolve' })).not.toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Reopen' })).not.toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Delete' })).not.toBeInTheDocument();
    expect(screen.queryByText('18+')).not.toBeInTheDocument();
  });

  it('prevents dismissing the issue thread modal while a comment submission is pending', async () => {
    const user = userEvent.setup();
    let resolveComment!: (response: Response) => void;

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      const method = init?.method ?? 'GET';
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ id: 'a1', username: 'admin', role: 'admin' }));
      }
      if (url.endsWith('/api/v1/issues') && method === 'GET') {
        return Response.json({
          items: [
            {
              id: '10',
              mediaType: 'tv',
              providerId: 'tmdb',
              externalId: '94605',
              title: 'Arcane',
              isAdult: false,
              issueType: 'subtitles',
              status: 'open',
              createdByUserId: 'u1',
              createdByUsername: 'alice',
              commentCount: 0,
              createdAt: '2026-12-29T10:00:00Z',
              updatedAt: '2026-12-29T10:00:00Z',
            },
          ],
        });
      }
      if (url.endsWith('/api/v1/issues/10') && method === 'GET') {
        return Response.json({
          id: '10',
          mediaType: 'tv',
          providerId: 'tmdb',
          externalId: '94605',
          title: 'Arcane',
          isAdult: false,
          issueType: 'subtitles',
          status: 'open',
          createdByUserId: 'u1',
          createdByUsername: 'alice',
          commentCount: 0,
          comments: [],
          createdAt: '2026-12-29T10:00:00Z',
          updatedAt: '2026-12-29T10:00:00Z',
        });
      }
      if (url.endsWith('/api/v1/issues/10/comments') && method === 'POST') {
        return new Promise<Response>((resolve) => {
          resolveComment = resolve;
        });
      }
      return Response.json({ ok: true });
    });

    renderWithAuth(<IssuesPage />);
    await user.click(await screen.findByRole('button', { name: /Comments.*0/i }));
    const dialog = await screen.findByRole('dialog', { name: /Arcane/i });
    await user.type(within(dialog).getByLabelText('Reply'), 'Investigating');
    await user.click(within(dialog).getByRole('button', { name: 'Post Comment' }));

    await user.keyboard('{Escape}');
    expect(screen.getByRole('dialog', { name: /Arcane/i })).toBeInTheDocument();

    resolveComment(
      Response.json(
        {
          id: 'c1',
          issueId: '10',
          userId: 'a1',
          username: 'admin',
          message: 'Investigating',
          createdAt: '2026-12-29T11:00:00Z',
        },
        { status: 201 },
      ),
    );
    await waitFor(() =>
      expect(within(dialog).getByRole('button', { name: 'Post Comment' })).toBeDisabled(),
    );
  });

  it('hydrates status, type, search, and active issue thread from URL query params', async () => {
    const { QueryClientProvider } = await import('@tanstack/react-query');
    const { ToastProvider } = await import('@uniseerr/arr-ui/primitives');
    const { render } = await import('@testing-library/react');
    const { MemoryRouter } = await import('react-router-dom');
    const { AuthGate } = await import('../../app/AuthGate');
    const { createTestQueryClient } = await import('../../test/renderWithAuth');

    const requestedUrls: string[] = [];
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = String(input);
      requestedUrls.push(url);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'user' }));
      }
      if (url.includes('/api/v1/issues/10')) {
        return Response.json({
          id: '10',
          mediaType: 'tv',
          providerId: 'tmdb',
          externalId: '94605',
          title: 'Arcane',
          isAdult: false,
          issueType: 'subtitles',
          status: 'open',
          commentCount: 1,
          comments: [
            {
              id: 'c1',
              issueId: '10',
              username: 'alice',
              message: 'Deep-linked thread comment',
              createdAt: '2026-12-29T10:00:00Z',
            },
          ],
          createdAt: '2026-12-29T10:00:00Z',
          updatedAt: '2026-12-29T10:00:00Z',
        });
      }
      if (url.includes('/api/v1/issues?')) {
        return Response.json({
          items: [
            {
              id: '10',
              mediaType: 'tv',
              providerId: 'tmdb',
              externalId: '94605',
              title: 'Arcane',
              isAdult: false,
              issueType: 'subtitles',
              status: 'open',
              commentCount: 1,
              createdAt: '2026-12-29T10:00:00Z',
              updatedAt: '2026-12-29T10:00:00Z',
            },
          ],
        });
      }
      return Response.json({ items: [] });
    });

    render(
      <QueryClientProvider client={createTestQueryClient()}>
        <ToastProvider>
          <MemoryRouter initialEntries={['/issues?status=open&type=subtitles&issue=10']}>
            <AuthGate>
              <IssuesPage />
            </AuthGate>
          </MemoryRouter>
        </ToastProvider>
      </QueryClientProvider>,
    );

    expect(await screen.findByText('Deep-linked thread comment')).toBeVisible();
    expect(
      requestedUrls.some((url) => url.includes('/api/v1/issues?status=open&issueType=subtitles')),
    ).toBe(true);
  });

  it('paginates with Previous/Next controls using limit/offset and resets page on filter change', async () => {
    const user = userEvent.setup();
    const requestedUrls: string[] = [];
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = String(input);
      requestedUrls.push(url);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'user' }));
      }
      if (url.includes('/api/v1/issues')) {
        const parsed = new URL(url, 'http://localhost');
        const offset = Number(parsed.searchParams.get('offset') ?? '0');
        const status = parsed.searchParams.get('status');
        if (status === 'open') {
          return Response.json({
            items: [
              {
                id: 'iss-open',
                mediaType: 'movie',
                providerId: 'tmdb',
                externalId: '55',
                title: 'Filtered Open Issue',
                isAdult: false,
                issueType: 'audio',
                status: 'open',
                commentCount: 0,
                createdAt: '2026-12-29T10:00:00Z',
                updatedAt: '2026-12-29T10:00:00Z',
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
                id: 'iss-p2',
                mediaType: 'movie',
                providerId: 'tmdb',
                externalId: '101',
                title: 'Issue Page Two',
                isAdult: false,
                issueType: 'video',
                status: 'resolved',
                commentCount: 0,
                createdAt: '2026-12-29T10:00:00Z',
                updatedAt: '2026-12-29T10:00:00Z',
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
              id: 'iss-p1',
              mediaType: 'movie',
              providerId: 'tmdb',
              externalId: '1',
              title: 'Issue Page One',
              isAdult: false,
              issueType: 'audio',
              status: 'open',
              commentCount: 0,
              createdAt: '2026-12-29T10:00:00Z',
              updatedAt: '2026-12-29T10:00:00Z',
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

    renderWithAuth(<IssuesPage />);
    expect(await screen.findByText('Issue Page One')).toBeVisible();
    expect(screen.getByText(/Showing 1–1 of 101/i)).toBeVisible();
    expect(screen.getByRole('button', { name: 'Previous' })).toBeDisabled();

    await user.click(screen.getByRole('button', { name: 'Next' }));
    expect(await screen.findByText('Issue Page Two')).toBeVisible();
    expect(requestedUrls.some((url) => url.includes('offset=100'))).toBe(true);

    await user.click(screen.getByRole('tab', { name: /Open/i }));
    expect(await screen.findByText('Filtered Open Issue')).toBeVisible();
    expect(
      requestedUrls.some(
        (url) => url.includes('/api/v1/issues?status=open') && !url.includes('offset=100'),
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
      return <div data-testid="issues-search">{location.search}</div>;
    }

    const requestedUrls: string[] = [];
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = String(input);
      requestedUrls.push(url);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'user' }));
      }
      if (url.includes('/api/v1/issues')) {
        const parsed = new URL(url, 'http://localhost');
        const q = parsed.searchParams.get('q');
        const offset = Number(parsed.searchParams.get('offset') ?? '0');
        if (q === 'Needle') {
          return Response.json({
            items: [
              {
                id: 'iss-server-match',
                mediaType: 'movie',
                providerId: 'tmdb',
                externalId: '999',
                title: 'Server Matched Issue',
                isAdult: false,
                issueType: 'audio',
                status: 'open',
                commentCount: 1,
                createdAt: '2026-12-29T10:00:00Z',
                updatedAt: '2026-12-29T10:00:00Z',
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
                id: 'iss-p2',
                mediaType: 'movie',
                providerId: 'tmdb',
                externalId: '101',
                title: 'Issue Page Two',
                isAdult: false,
                issueType: 'video',
                status: 'resolved',
                commentCount: 0,
                createdAt: '2026-12-29T10:00:00Z',
                updatedAt: '2026-12-29T10:00:00Z',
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
              id: 'iss-p1',
              mediaType: 'movie',
              providerId: 'tmdb',
              externalId: '1',
              title: 'Issue Page One',
              isAdult: false,
              issueType: 'audio',
              status: 'open',
              commentCount: 0,
              createdAt: '2026-12-29T10:00:00Z',
              updatedAt: '2026-12-29T10:00:00Z',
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
          <MemoryRouter initialEntries={['/issues?page=2']}>
            <AuthGate>
              <IssuesPage />
              <SearchProbe />
            </AuthGate>
          </MemoryRouter>
        </ToastProvider>
      </QueryClientProvider>,
    );

    expect(await screen.findByText('Issue Page Two')).toBeVisible();
    await user.type(screen.getByLabelText('Filter issues'), 'Needle');

    // Displays server-returned row directly even though its fields do not contain "Needle".
    expect(await screen.findByText('Server Matched Issue')).toBeVisible();
    await waitFor(() => {
      expect(screen.getByTestId('issues-search')).toHaveTextContent('?q=Needle');
    });
    expect(
      requestedUrls.some(
        (url) => url.includes('/api/v1/issues?q=Needle') && !url.includes('offset=100'),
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
      if (url.includes('/api/v1/issues')) {
        requestedUrls.push(url);
        const parsed = new URL(url, 'http://localhost');
        const q = parsed.searchParams.get('q');
        return Response.json({
          items: [
            {
              id: q ? `iss-${q}` : 'iss-all',
              mediaType: 'movie',
              providerId: 'tmdb',
              externalId: '1',
              title: q ? `Issue ${q}` : 'All Issues',
              isAdult: false,
              issueType: 'audio',
              status: 'open',
              commentCount: 0,
              createdAt: '2026-12-29T10:00:00Z',
              updatedAt: '2026-12-29T10:00:00Z',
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
          <MemoryRouter initialEntries={['/issues?q=Old']}>
            <AuthGate>
              <IssuesPage />
            </AuthGate>
          </MemoryRouter>
        </ToastProvider>
      </QueryClientProvider>,
    );

    expect(await screen.findByText('Issue Old')).toBeVisible();
    requestedUrls.length = 0;

    const input = screen.getByLabelText('Filter issues');
    fireEvent.change(input, { target: { value: '' } });
    fireEvent.change(input, { target: { value: 'New' } });

    expect(await screen.findByText('Issue New')).toBeVisible();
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
      if (url.includes('/api/v1/issues')) {
        requestedUrls.push(url);
        const parsed = new URL(url, 'http://localhost');
        const q = parsed.searchParams.get('q') ?? 'none';
        return Response.json({
          items: [
            {
              id: `iss-${q}`,
              mediaType: 'movie',
              providerId: 'tmdb',
              externalId: '1',
              title: `Issue ${q}`,
              isAdult: false,
              issueType: 'audio',
              status: 'open',
              commentCount: 0,
              createdAt: '2026-12-29T10:00:00Z',
              updatedAt: '2026-12-29T10:00:00Z',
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
          <MemoryRouter initialEntries={['/issues?q=First&page=2']}>
            <AuthGate>
              <IssuesPage />
              <NavProbe />
            </AuthGate>
          </MemoryRouter>
        </ToastProvider>
      </QueryClientProvider>,
    );

    expect(await screen.findByText('Issue First')).toBeVisible();
    requestedUrls.length = 0;

    act(() => {
      nav('/issues?q=Second');
    });

    expect(await screen.findByText('Issue Second')).toBeVisible();
    expect(requestedUrls.some((url) => url.includes('q=First'))).toBe(false);
    expect(requestedUrls[0]).toContain('q=Second');
  });

  it('preserves trailing space in search input after debounced trimmed URL sync', async () => {
    const user = userEvent.setup();
    const { useLocation } = await import('react-router-dom');

    function SearchProbe() {
      const location = useLocation();
      return <div data-testid="issues-search">{location.search}</div>;
    }

    const requestedQueries: Array<string | null> = [];
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ role: 'user' }));
      }
      if (url.includes('/api/v1/issues')) {
        const parsed = new URL(url, 'http://localhost');
        requestedQueries.push(parsed.searchParams.get('q'));
        return Response.json({
          items: [
            {
              id: 'iss-star',
              mediaType: 'movie',
              providerId: 'tmdb',
              externalId: '1',
              title: 'Star Wars',
              isAdult: false,
              issueType: 'audio',
              status: 'open',
              commentCount: 0,
              createdAt: '2026-12-29T10:00:00Z',
              updatedAt: '2026-12-29T10:00:00Z',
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
          <MemoryRouter initialEntries={['/issues']}>
            <AuthGate>
              <IssuesPage />
              <SearchProbe />
            </AuthGate>
          </MemoryRouter>
        </ToastProvider>
      </QueryClientProvider>,
    );

    expect(await screen.findByText('Star Wars')).toBeVisible();
    const input = screen.getByLabelText('Filter issues');
    await user.type(input, 'Star ');

    await waitFor(() => {
      expect(screen.getByTestId('issues-search')).toHaveTextContent('?q=Star');
    });
    expect(input).toHaveValue('Star ');

    await user.type(input, 'Wars');
    expect(input).toHaveValue('Star Wars');
    await waitFor(() => {
      expect(requestedQueries).toContain('Star Wars');
    });
  });
});
