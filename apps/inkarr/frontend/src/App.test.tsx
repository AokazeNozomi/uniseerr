import { render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { App } from './App';
import { jsonResponse } from './test/http_fixtures';

function mockEmptyShellEndpoints(url: string): Response | null {
  if (url === '/api/v1/library?page=1&limit=50') {
    return jsonResponse({ items: [] });
  }
  if (url === '/api/v1/queue') {
    return jsonResponse({ items: [] });
  }
  if (url === '/api/v1/requests') {
    return jsonResponse({ items: [] });
  }
  if (url === '/api/v1/extensions') {
    return jsonResponse({ items: [] });
  }
  return null;
}

describe('App shell, theme, and external authentication mode', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
    window.history.replaceState({}, '', '/');
  });

  it('renders external authentication notice with Retry and no password inputs when unauthenticated', async () => {
    const user = userEvent.setup();
    let statusCalls = 0;

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/auth/status') {
        statusCalls += 1;
        return jsonResponse({
          authMode: 'external',
          setupRequired: false,
          authenticated: false,
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    const { container } = render(<App />);

    expect(
      await screen.findByRole('heading', { name: 'External Authentication Required' }),
    ).toBeInTheDocument();
    expect(screen.getByText('Remote-User')).toBeInTheDocument();
    expect(screen.getByText('TRUSTED_PROXIES')).toBeInTheDocument();
    expect(container.querySelectorAll('input[type="password"]')).toHaveLength(0);
    expect(document.documentElement.dataset.accent).toBe('emerald');

    const retryButton = screen.getByRole('button', { name: 'Retry' });
    await user.click(retryButton);

    await waitFor(() => {
      expect(statusCalls).toBe(2);
    });
  });

  it('renders the app without local Sign out buttons when externally authenticated', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/auth/status') {
        return jsonResponse({
          authMode: 'external',
          setupRequired: false,
          authenticated: true,
          username: 'proxy-user',
        });
      }
      const fallback = mockEmptyShellEndpoints(url);
      if (fallback) return fallback;
      throw new Error(`Unexpected fetch: ${url}`);
    });

    render(<App />);

    expect(await screen.findByText('proxy-user')).toBeInTheDocument();
    expect(screen.queryAllByRole('button', { name: /sign out/i })).toHaveLength(0);
    expect(document.documentElement.dataset.accent).toBe('emerald');
  });

  it('wires queueCount, reviewCount, portrait aspect, libraryKeys, and queuedKeys into ArrAppShell and ArrBrowseView', async () => {
    const user = userEvent.setup();
    const sha = 'a'.repeat(64);

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/auth/status') {
        return jsonResponse({
          authMode: 'local',
          setupRequired: false,
          authenticated: true,
          username: 'curator',
        });
      }
      if (url === '/api/v1/library?page=1&limit=50') {
        return jsonResponse({
          items: [
            {
              externalId: 'local-1',
              providerId: 'local',
              canonicalIds: { local: 'local-1', anilist: '105398' },
              title: 'Existing Library Manga',
              capabilitiesState: { chapterCount: 5, pageCount: 100 },
            },
          ],
        });
      }
      if (url === '/api/v1/queue') {
        return jsonResponse({
          items: [
            { id: 1, jobType: 'import', status: 'running', payload: {} },
          ],
        });
      }
      if (url === '/api/v1/requests' && (!init?.method || init.method === 'GET')) {
        return jsonResponse({
          items: [
            {
              remoteRequestId: 'req-1',
              title: 'Queued Request',
              status: 'queued',
              progressPercent: 10,
              stage: 'queued',
            },
          ],
        });
      }
      if (url === '/api/v1/requests' && init?.method === 'POST') {
        return jsonResponse({
          remoteRequestId: 'req-2',
          title: 'New Discover Manga',
          status: 'queued',
          progressPercent: 0,
          stage: 'queued',
        });
      }
      if (url === '/api/v1/extensions') {
        return jsonResponse({
          items: [
            {
              id: 'ext-pending',
              repoId: 'repo-1',
              name: 'Needs Review',
              version: '1.0.0',
              ecosystem: 'aidoku',
              downloadUrl: 'https://example.org/ext.aix',
              sha256: sha,
              status: 'pending_approval',
              installed: true,
            },
          ],
        });
      }
      if (url === '/api/v1/system/status') {
        return jsonResponse({
          providers: [
            { id: 'anilist', name: 'AniList', enabled: true, ecosystem: 'aidoku' },
          ],
        });
      }
      if (url.startsWith('/api/v1/catalog/browse?')) {
        return jsonResponse({
          items: [
            {
              providerId: 'anilist',
              externalId: '105398',
              title: 'Existing Library Manga',
              contentRating: 'safe',
              coverRef: 'cover-1',
            },
            {
              providerId: 'anilist',
              externalId: '200001',
              title: 'New Discover Manga',
              contentRating: 'safe',
              coverRef: 'cover-2',
            },
          ],
          hasMore: false,
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    render(<App />);

    const primaryNav = await screen.findByRole('navigation', { name: 'Primary navigation' });
    await waitFor(() => {
      expect(within(primaryNav).getByRole('button', { name: /Queue\s+2/i })).toBeInTheDocument();
      expect(within(primaryNav).getByRole('button', { name: /Extensions\s+1/i })).toBeInTheDocument();
    });

    await user.click(within(primaryNav).getByRole('button', { name: /Browse/i }));

    expect(await screen.findByText('Existing Library Manga')).toBeInTheDocument();
    const existingCard = screen.getByText('Existing Library Manga').closest('article')!;
    const newCard = screen.getByText('New Discover Manga').closest('article')!;

    expect(within(existingCard).getAllByText('In Library').length).toBeGreaterThanOrEqual(1);
    expect(
      within(existingCard).getByRole('button', { name: 'Queue Existing Library Manga' }),
    ).toBeDisabled();
    expect(existingCard.querySelector('.aspect-\\[2\\/3\\]')).not.toBeNull();

    await user.click(within(newCard).getByRole('button', { name: 'Queue New Discover Manga' }));

    await waitFor(() => {
      expect(within(newCard).getAllByText('Queued').length).toBeGreaterThanOrEqual(1);
      expect(
        within(newCard).getByRole('button', { name: 'Queue New Discover Manga' }),
      ).toBeDisabled();
      expect(within(primaryNav).getByRole('button', { name: /Queue\s+3/i })).toBeInTheDocument();
    });
  });

  it('keeps active unpromoted job mediaKey across Queue -> Browse and cancels stale badge fetches on logout', async () => {
    const user = userEvent.setup();
    let authenticated = true;
    let queueCalls = 0;
    let extCalls = 0;
    let resolveStaleQueue!: (response: Response) => void;
    let resolveStaleExtensions!: (response: Response) => void;

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/auth/status') {
        return jsonResponse({
          authMode: 'local',
          setupRequired: false,
          authenticated,
          username: authenticated ? 'alice' : null,
        });
      }
      if (url === '/api/v1/auth/logout' && init?.method === 'POST') {
        authenticated = false;
        return new Response(null, { status: 204 });
      }
      if (url === '/api/v1/auth/login' && init?.method === 'POST') {
        authenticated = true;
        return jsonResponse({
          authMode: 'local',
          setupRequired: false,
          authenticated: true,
          username: 'bob',
        });
      }
      if (url === '/api/v1/library?page=1&limit=50') {
        return jsonResponse({ items: [] });
      }
      if (url === '/api/v1/requests') {
        return jsonResponse({
          items: authenticated && queueCalls <= 2
            ? [{ remoteRequestId: 'req-unpromoted', status: 'queued' }]
            : [],
        });
      }
      if (url === '/api/v1/queue') {
        queueCalls += 1;
        if (queueCalls <= 2) {
          return jsonResponse({
            items: [
              {
                id: 7,
                jobType: 'fulfill_request',
                status: 'running',
                payload: {
                  request: {
                    providerId: 'anilist',
                    externalId: 'UNPROMOTED-7',
                    title: 'Unpromoted Manga',
                  },
                },
              },
            ],
          });
        }
        if (queueCalls === 3) {
          return new Promise<Response>((resolve) => {
            resolveStaleQueue = resolve;
          });
        }
        return jsonResponse({ items: [] });
      }
      if (url === '/api/v1/extensions') {
        extCalls += 1;
        if (extCalls === 1) {
          return jsonResponse({ items: [] });
        }
        if (extCalls === 2) {
          return new Promise<Response>((resolve) => {
            resolveStaleExtensions = resolve;
          });
        }
        return jsonResponse({ items: [] });
      }
      if (url === '/api/v1/system/status') {
        return jsonResponse({
          providers: [{ id: 'anilist', name: 'AniList', enabled: true, ecosystem: 'aidoku' }],
        });
      }
      if (url.startsWith('/api/v1/catalog/browse?')) {
        return jsonResponse({
          items: [
            {
              providerId: 'anilist',
              externalId: 'UNPROMOTED-7',
              title: 'Unpromoted Manga',
              contentRating: 'safe',
            },
          ],
          hasMore: false,
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    render(<App />);

    const primaryNav = await screen.findByRole('navigation', { name: 'Primary navigation' });
    await waitFor(() => {
      expect(within(primaryNav).getByRole('button', { name: /Queue/i })).toHaveTextContent('2');
    });

    // Visit Queue while unpromoted job has no libraryExternalId, then return to Browse.
    await user.click(within(primaryNav).getByRole('button', { name: /Queue/i }));
    await screen.findByRole('button', { name: 'Cancel request req-unpromoted' });
    await user.click(within(primaryNav).getByRole('button', { name: 'Browse' }));
    const unpromotedCard = (await screen.findByText('Unpromoted Manga')).closest('article')!;
    expect(within(unpromotedCard).getAllByText('Queued').length).toBeGreaterThanOrEqual(1);

    // Mount Extensions (fires extCalls === 2) and Queue (fires queueCalls === 3), then sign out before they resolve.
    await user.click(within(primaryNav).getByRole('button', { name: 'Extensions' }));
    await user.click(within(primaryNav).getByRole('button', { name: /Queue/i }));
    await waitFor(() => {
      expect(extCalls).toBe(2);
      expect(queueCalls).toBe(3);
    });

    await user.click(screen.getAllByRole('button', { name: /sign out/i })[0]);
    expect(await screen.findByRole('button', { name: 'Sign in' })).toBeInTheDocument();

    await user.type(screen.getByLabelText('Username'), 'bob');
    await user.type(screen.getByLabelText('Password'), 'password-1234');
    await user.click(screen.getByRole('button', { name: 'Sign in' }));
    expect(await screen.findByText('bob')).toBeInTheDocument();

    resolveStaleQueue(
      jsonResponse({
        items: [{ id: 99, jobType: 'import', status: 'running', payload: {} }],
      }),
    );
    resolveStaleExtensions(
      jsonResponse({
        items: [
          {
            id: 'stale-ext',
            repoId: 'repo-1',
            name: 'Stale',
            version: '1.0.0',
            ecosystem: 'aidoku',
            downloadUrl: 'https://example.org/stale.aix',
            sha256: 'a'.repeat(64),
            status: 'digest_changed',
            installed: true,
          },
        ],
      }),
    );
    await Promise.resolve();
    await Promise.resolve();

    const navAfterRelogin = screen.getByRole('navigation', { name: 'Primary navigation' });
    await waitFor(() => {
      expect(queueCalls).toBeGreaterThanOrEqual(4);
      expect(extCalls).toBeGreaterThanOrEqual(3);
    });
    expect(within(navAfterRelogin).getByRole('button', { name: 'Queue' })).not.toHaveTextContent(
      '1',
    );
    expect(
      within(navAfterRelogin).getByRole('button', { name: 'Extensions' }),
    ).not.toHaveTextContent('1');
  });
});
