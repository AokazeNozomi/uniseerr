import { screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { InkarrRoutes } from './App';
import { jsonResponse } from './test/http_fixtures';
import { renderWithProviders } from './test/renderWithProviders';

function mockEmptyShellEndpoints(url: string): Response | null {
  if (url === '/api/v1/library?page=1&limit=200') {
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

    const { container } = renderWithProviders(<InkarrRoutes />, {
      initialEntries: ['/library'],
    });

    expect(
      await screen.findByRole('heading', { name: 'External Authentication Required' }),
    ).toBeInTheDocument();
    expect(screen.getByText('Remote-User')).toBeInTheDocument();
    expect(screen.getByText('TRUSTED_PROXIES')).toBeInTheDocument();
    expect(container.querySelectorAll('input[type="password"]')).toHaveLength(0);
    expect(document.documentElement.dataset.accent).toBe('emerald');

    await user.click(screen.getByRole('button', { name: 'Retry' }));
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

    renderWithProviders(<InkarrRoutes />, { initialEntries: ['/library'] });

    expect(await screen.findByText('proxy-user')).toBeInTheDocument();
    expect(screen.queryAllByRole('button', { name: /sign out/i })).toHaveLength(0);
    expect(document.documentElement.dataset.accent).toBe('emerald');
  });

  it('wires live queueCount, reviewCount, portrait aspect, libraryKeys, and queuedKeys through shared React Query cache', async () => {
    const user = userEvent.setup();
    const sha = 'a'.repeat(64);
    const jobs: Array<Record<string, unknown>> = [
      { id: 1, jobType: 'import', status: 'running', payload: {} },
    ];
    const requests: Array<Record<string, unknown>> = [
      {
        remoteRequestId: 'req-1',
        title: 'Queued Request',
        status: 'queued',
        progressPercent: 10,
        stage: 'queued',
      },
    ];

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
      if (url === '/api/v1/library?page=1&limit=200') {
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
        return jsonResponse({ items: jobs });
      }
      if (url === '/api/v1/requests' && (!init?.method || init.method === 'GET')) {
        return jsonResponse({ items: requests });
      }
      if (url === '/api/v1/requests' && init?.method === 'POST') {
        const body = JSON.parse(String(init.body)) as { providerId: string; externalId: string; title: string };
        requests.push({
          remoteRequestId: 'req-2',
          title: body.title,
          status: 'queued',
          libraryExternalId: `${body.providerId}:${body.externalId}`,
          progressPercent: 0,
          stage: 'queued',
        });
        return jsonResponse({
          remoteRequestId: 'req-2',
          title: body.title,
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

    renderWithProviders(<InkarrRoutes />, { initialEntries: ['/library'] });

    const primaryNav = await screen.findByRole('navigation', { name: 'Primary navigation' });
    await waitFor(() => {
      expect(within(primaryNav).getByRole('link', { name: /Queue\s+2/i })).toHaveAttribute('href', '/queue');
      expect(within(primaryNav).getByRole('link', { name: /Extensions\s+1/i })).toHaveAttribute('href', '/extensions');
    });

    await user.click(within(primaryNav).getByRole('link', { name: /Browse/i }));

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
      expect(within(primaryNav).getByRole('link', { name: /Queue\s+3/i })).toBeInTheDocument();
    });
  });

  it('preserves deep link across 401 session reset and cancels stale badge fetches on logout', async () => {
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
      if (url === '/api/v1/library?page=1&limit=200') {
        return jsonResponse({ items: [] });
      }
      if (url === '/api/v1/requests') {
        return jsonResponse({ items: [] });
      }
      if (url === '/api/v1/queue') {
        queueCalls += 1;
        if (queueCalls === 1) {
          return new Promise<Response>((resolve) => {
            resolveStaleQueue = resolve;
          });
        }
        return jsonResponse({ items: [] });
      }
      if (url === '/api/v1/extensions') {
        extCalls += 1;
        if (extCalls === 1) {
          return new Promise<Response>((resolve) => {
            resolveStaleExtensions = resolve;
          });
        }
        return jsonResponse({ items: [] });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    const { router } = renderWithProviders(<InkarrRoutes />, {
      initialEntries: ['/queue?tab=history'],
    });

    expect(await screen.findByText('alice')).toBeInTheDocument();
    await waitFor(() => {
      expect(queueCalls).toBe(1);
      expect(extCalls).toBe(1);
    });

    await user.click(screen.getAllByRole('button', { name: /sign out/i })[0]);
    expect(await screen.findByRole('button', { name: 'Sign in' })).toBeInTheDocument();

    await user.type(screen.getByLabelText('Username'), 'bob');
    await user.type(screen.getByLabelText('Password'), 'password-1234');
    await user.click(screen.getByRole('button', { name: 'Sign in' }));
    expect(await screen.findByText('bob')).toBeInTheDocument();
    expect(router.state.location.pathname).toBe('/queue');
    expect(router.state.location.search).toBe('?tab=history');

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
      expect(queueCalls).toBeGreaterThanOrEqual(2);
      expect(extCalls).toBeGreaterThanOrEqual(2);
    });
    expect(within(navAfterRelogin).getByRole('link', { name: 'Queue' })).not.toHaveTextContent(
      '1',
    );
    expect(
      within(navAfterRelogin).getByRole('link', { name: 'Extensions' }),
    ).not.toHaveTextContent('1');
  });
});
