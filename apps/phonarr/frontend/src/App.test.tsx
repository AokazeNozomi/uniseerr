import { screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { PhonarrRoutes } from './App';
import { jsonResponse } from './test/http_fixtures';
import { renderWithProviders } from './test/renderWithProviders';

describe('App shell & theme', () => {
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

    const { container } = renderWithProviders(<PhonarrRoutes />, {
      initialEntries: ['/library'],
    });

    expect(
      await screen.findByRole('heading', { name: 'External Authentication Required' }),
    ).toBeInTheDocument();
    expect(screen.getByText('Remote-User')).toBeInTheDocument();
    expect(screen.getByText('TRUSTED_PROXIES')).toBeInTheDocument();
    expect(container.querySelectorAll('input[type="password"]')).toHaveLength(0);

    await user.click(screen.getByRole('button', { name: 'Retry' }));
    await waitFor(() => {
      expect(statusCalls).toBe(2);
    });
  });

  it('applies amber accent, renders nav link badges, and wires libraryKeys/queuedKeys into landscape Browse', async () => {
    const user = userEvent.setup();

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
      if (url === '/api/v1/library?page=1&limit=200') {
        return jsonResponse({
          items: [
            {
              externalId: 'work-in-lib',
              providerId: 'sample-audio',
              title: 'Owned Work',
              capabilitiesState: { trackCount: 2, extrasCount: 0 },
            },
          ],
        });
      }
      if (url === '/api/v1/queue') {
        return jsonResponse({
          items: [
            {
              id: 10,
              jobType: 'fulfill_request',
              status: 'running',
              payload: {
                request: { providerId: 'sample-audio', externalId: 'work-queued' },
              },
            },
          ],
        });
      }
      if (url === '/api/v1/requests') {
        return jsonResponse({
          items: [{ remoteRequestId: 'req-1', status: 'queued' }],
        });
      }
      if (url === '/api/v1/extensions') {
        return jsonResponse({
          items: [
            {
              id: 'ext-review',
              repoId: 'repo-1',
              name: 'Needs Review',
              version: '1.0.0',
              downloadUrl: 'https://example.org/ext.px',
              sha256: 'a'.repeat(64),
              status: 'digest_changed',
              installed: true,
            },
          ],
        });
      }
      if (url === '/api/v1/system/status') {
        return jsonResponse({
          providers: [{ id: 'sample-audio', name: 'Sample Audio', enabled: true }],
        });
      }
      if (url.startsWith('/api/v1/catalog/browse?')) {
        return jsonResponse({
          hasMore: false,
          items: [
            {
              providerId: 'sample-audio',
              externalId: 'work-in-lib',
              title: 'Owned Work',
              contentRating: 'safe',
            },
            {
              providerId: 'sample-audio',
              externalId: 'work-queued',
              title: 'Queued Work',
              contentRating: 'safe',
            },
          ],
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    renderWithProviders(<PhonarrRoutes />, { initialEntries: ['/library'] });

    expect(await screen.findByText('proxy-user')).toBeInTheDocument();
    expect(document.documentElement.dataset.accent).toBe('amber');
    expect(screen.queryAllByRole('button', { name: /sign out/i })).toHaveLength(0);

    const primaryNav = screen.getByRole('navigation', { name: 'Primary navigation' });
    await waitFor(() => {
      expect(within(primaryNav).getByRole('link', { name: /Queue/i })).toHaveTextContent('2');
      expect(within(primaryNav).getByRole('link', { name: /Extensions/i })).toHaveTextContent('1');
    });

    await user.click(within(primaryNav).getByRole('link', { name: 'Browse' }));

    const ownedCard = (await screen.findByText('Owned Work')).closest('article')!;
    const queuedCard = screen.getByText('Queued Work').closest('article')!;

    expect(within(ownedCard).getAllByText('In Library').length).toBeGreaterThanOrEqual(1);
    expect(within(queuedCard).getAllByText('Queued').length).toBeGreaterThanOrEqual(1);
    expect(ownedCard.querySelector('.aspect-\\[4\\/3\\]')).not.toBeNull();
  });

  it('updates sidebar review and queue badges and keeps active unpromoted job queuedKeys across Queue -> Browse', async () => {
    const user = userEvent.setup();
    let extensionStatus: 'digest_changed' | 'approved' = 'digest_changed';
    let requestStatus = 'queued';
    let jobStatus = 'running';

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/auth/status') {
        return jsonResponse({
          authMode: 'external',
          setupRequired: false,
          authenticated: true,
          username: 'proxy-user',
        });
      }
      if (url === '/api/v1/library?page=1&limit=200') {
        return jsonResponse({ items: [] });
      }
      if (url === '/api/v1/queue') {
        return jsonResponse({
          items: [
            {
              id: 42,
              jobType: 'fulfill_request',
              status: jobStatus,
              payload: {
                request: {
                  providerId: 'sample-audio',
                  externalId: 'RJ0001',
                  title: 'Unpromoted Work',
                },
              },
            },
          ],
        });
      }
      if (url === '/api/v1/requests' && (!init?.method || init.method === 'GET')) {
        return jsonResponse({
          items: [{ remoteRequestId: 'req-1', status: requestStatus }],
        });
      }
      if (url === '/api/v1/requests/req-1' && init?.method === 'DELETE') {
        requestStatus = 'cancelled';
        jobStatus = 'cancelled';
        return jsonResponse({
          remoteRequestId: 'req-1',
          status: 'cancelled',
        });
      }
      if (url === '/api/v1/system/status') {
        return jsonResponse({
          providers: [{ id: 'sample-audio', name: 'Sample Audio', enabled: true }],
        });
      }
      if (url.startsWith('/api/v1/catalog/browse?')) {
        return jsonResponse({
          hasMore: false,
          items: [
            {
              providerId: 'sample-audio',
              externalId: 'RJ0001',
              title: 'Unpromoted Work',
              contentRating: 'safe',
            },
          ],
        });
      }
      if (url === '/api/v1/extensions') {
        return jsonResponse({
          items: [
            {
              id: 'ext-review',
              repoId: 'repo-1',
              name: 'Needs Review',
              version: '1.0.0',
              downloadUrl: 'https://example.org/ext.px',
              sha256: 'a'.repeat(64),
              status: extensionStatus,
              installed: true,
              enabled: extensionStatus === 'approved',
            },
          ],
        });
      }
      if (url === '/api/v1/extensions/repos') {
        return jsonResponse({ items: [] });
      }
      if (url === '/api/v1/extensions/ext-review/approve' && init?.method === 'POST') {
        extensionStatus = 'approved';
        return jsonResponse({
          id: 'ext-review',
          repoId: 'repo-1',
          name: 'Needs Review',
          version: '1.0.0',
          downloadUrl: 'https://example.org/ext.px',
          sha256: 'a'.repeat(64),
          status: 'approved',
          installed: true,
          enabled: true,
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    renderWithProviders(<PhonarrRoutes />, { initialEntries: ['/library'] });

    const primaryNav = await screen.findByRole('navigation', { name: 'Primary navigation' });
    await waitFor(() => {
      expect(within(primaryNav).getByRole('link', { name: /Queue/i })).toHaveTextContent('2');
      expect(within(primaryNav).getByRole('link', { name: /Extensions/i })).toHaveTextContent('1');
    });

    await user.click(within(primaryNav).getByRole('link', { name: /Queue/i }));
    await screen.findByRole('button', { name: 'Cancel request req-1' });
    await user.click(within(primaryNav).getByRole('link', { name: 'Browse' }));
    const unpromotedCard = (await screen.findByText('Unpromoted Work')).closest('article')!;
    expect(within(unpromotedCard).getAllByText('Queued').length).toBeGreaterThanOrEqual(1);

    await user.click(within(primaryNav).getByRole('link', { name: /Queue/i }));
    await user.click(await screen.findByRole('button', { name: 'Cancel request req-1' }));
    await waitFor(() => {
      expect(within(primaryNav).getByRole('link', { name: 'Queue' })).not.toHaveTextContent('2');
    });

    await user.click(within(primaryNav).getByRole('link', { name: /Extensions/i }));
    await user.click(await screen.findByRole('button', { name: 'Review Trust Gate' }));
    await user.click(await screen.findByRole('button', { name: 'Approve' }));
    await waitFor(() => {
      expect(within(primaryNav).getByRole('link', { name: 'Extensions' })).not.toHaveTextContent(
        '1',
      );
    });
  });

  it('cancels in-flight badge fetches on logout so stale counts never reappear after re-login', async () => {
    const user = userEvent.setup();
    let authenticated = true;
    let resolveStaleQueue!: (response: Response) => void;
    let resolveStaleExtensions!: (response: Response) => void;
    let queueCalls = 0;
    let extCalls = 0;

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

    const { router } = renderWithProviders(<PhonarrRoutes />, {
      initialEntries: ['/browse?provider=ext-1'],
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
    expect(router.state.location.pathname).toBe('/browse');
    expect(router.state.location.search).toBe('?provider=ext-1');

    resolveStaleQueue(
      jsonResponse({
        items: [{ id: 1, jobType: 'fulfill_request', status: 'running', payload: {} }],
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
            downloadUrl: 'https://example.org/stale.px',
            sha256: 'a'.repeat(64),
            status: 'digest_changed',
            installed: true,
          },
        ],
      }),
    );
    await Promise.resolve();
    await Promise.resolve();

    const primaryNav = screen.getByRole('navigation', { name: 'Primary navigation' });
    await waitFor(() => {
      expect(queueCalls).toBeGreaterThanOrEqual(2);
      expect(extCalls).toBeGreaterThanOrEqual(2);
    });
    expect(within(primaryNav).getByRole('link', { name: 'Queue' })).not.toHaveTextContent('1');
    expect(within(primaryNav).getByRole('link', { name: 'Extensions' })).not.toHaveTextContent(
      '1',
    );
  });
});
