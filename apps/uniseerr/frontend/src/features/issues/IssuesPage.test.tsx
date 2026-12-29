import { screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { makeAuthStatus, renderWithAuth } from '../../test/renderWithAuth';
import { IssuesPage } from './IssuesPage';

describe('IssuesPage', () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  it('renders tabs, filters by status and issue type, posts comments, and lets admin resolve/reopen/delete', async () => {
    const user = userEvent.setup();
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      const method = init?.method ?? 'GET';
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(
          makeAuthStatus({ id: 'a1', username: 'admin', role: 'admin', allowAdult: true }),
        );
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

    renderWithAuth(<IssuesPage />);

    expect(await screen.findByText('Arcane')).toBeVisible();
    expect(screen.getByText('Adult Comic')).toBeVisible();
    expect(screen.getByText('18+')).toBeVisible();
    expect(screen.getByText('S1 E3')).toBeVisible();
    expect(screen.getByRole('link', { name: 'Arcane' })).toHaveAttribute(
      'href',
      '/media/tv/tmdb/94605',
    );

    // Filter tabs
    await user.click(screen.getByRole('tab', { name: /Open/i }));
    expect(screen.getByText('Arcane')).toBeVisible();
    expect(screen.queryByText('Adult Comic')).not.toBeInTheDocument();

    await user.click(screen.getByRole('tab', { name: /Resolved/i }));
    expect(screen.getByText('Adult Comic')).toBeVisible();
    expect(screen.queryByText('Arcane')).not.toBeInTheDocument();

    // Filter by issue type
    await user.click(screen.getByRole('tab', { name: /All/i }));
    await user.click(screen.getByRole('button', { name: 'Subtitles' }));
    expect(screen.getByText('Arcane')).toBeVisible();
    expect(screen.queryByText('Adult Comic')).not.toBeInTheDocument();
    await user.click(screen.getByRole('button', { name: 'All types' }));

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
    await user.click(within(dialog).getByRole('button', { name: 'Close dialog' }));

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
});
