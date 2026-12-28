import { QueryClientProvider } from '@tanstack/react-query';
import { render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router-dom';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { AuthGate } from '../../app/AuthGate';
import type { WatchRule } from '../../core/api/types';
import { ToastProvider } from '../../core/ui/ToastProvider';
import { createTestQueryClient, makeAuthStatus } from '../../test/renderWithAuth';
import { WatchRulesPage } from './WatchRulesPage';

function renderWatchRules(initialEntry = '/watch-rules') {
  const queryClient = createTestQueryClient();
  return render(
    <QueryClientProvider client={queryClient}>
      <ToastProvider>
        <MemoryRouter initialEntries={[initialEntry]}>
          <AuthGate>
            <WatchRulesPage />
          </AuthGate>
        </MemoryRouter>
      </ToastProvider>
    </QueryClientProvider>,
  );
}

describe('WatchRulesPage', () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  it('creates via modal + SearchableSelect, runs rules now, resumes, and confirms delete', async () => {
    const user = userEvent.setup();
    let rules: WatchRule[] = [
      {
        id: '1',
        name: 'Paused Adult Rule',
        mediaType: 'manga',
        providerId: 'sample',
        query: 'artist',
        maxPages: 2,
        isAdult: true,
        autoRequest: false,
        enabled: false,
        autoPaused: true,
        autoPauseReason: 'Paused because adult content access was revoked.',
      },
      {
        id: '3',
        name: 'Active Anime Rule',
        mediaType: 'anime',
        providerId: 'anilist',
        query: 'mecha',
        maxPages: 3,
        isAdult: false,
        autoRequest: false,
        enabled: true,
        autoPaused: false,
        lastRunAt: '2026-02-01T10:00:00Z',
      },
    ];
    const auth = makeAuthStatus({ role: 'user', allowAdult: true });

    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(auth);
      }
      if (url.endsWith('/api/v1/discover/providers')) {
        return Response.json({
          items: [
            {
              id: 'anilist',
              name: 'AniList',
              media: ['anime', 'manga'],
              contentRating: 'mixed',
              languages: ['en'],
              rails: [],
              showInDiscover: true,
              isBuiltin: true,
            },
            {
              id: 'tmdb',
              name: 'TMDB',
              media: ['movie', 'tv'],
              contentRating: 'safe',
              languages: ['en'],
              rails: [],
              showInDiscover: true,
              isBuiltin: true,
            },
          ],
        });
      }
      if (url.endsWith('/api/v1/watch-rules/3/run') && init?.method === 'POST') {
        return Response.json({ ruleId: '3', pagesScanned: 2, matches: [{ id: 'a' }] });
      }
      if (url.endsWith('/api/v1/watch-rules') && init?.method === 'POST') {
        const body = JSON.parse(String(init.body)) as Omit<
          WatchRule,
          'id' | 'enabled' | 'autoPaused'
        >;
        const created: WatchRule = {
          id: '2',
          ...body,
          autoRequest: body.autoRequest ?? false,
          enabled: true,
          autoPaused: false,
        };
        rules = [...rules, created];
        return Response.json(created, { status: 201 });
      }
      if (url.endsWith('/api/v1/watch-rules/1') && init?.method === 'PATCH') {
        const patch = JSON.parse(String(init.body)) as Partial<WatchRule>;
        rules = rules.map((rule) => (rule.id === '1' ? { ...rule, ...patch } : rule));
        return Response.json(rules[0]);
      }
      if (url.endsWith('/api/v1/watch-rules/1') && init?.method === 'DELETE') {
        rules = rules.filter((rule) => rule.id !== '1');
        return new Response(null, { status: 204 });
      }
      return Response.json({ items: rules });
    });

    renderWatchRules();
    expect(await screen.findByText('Paused Adult Rule')).toBeVisible();
    expect(screen.getByText('Auto-Paused')).toBeVisible();
    expect(screen.getByText(/Last run:/i)).toBeVisible();

    // Run Now executes POST /api/v1/watch-rules/3/run.
    const runButtons = screen.getAllByRole('button', { name: 'Run Now' });
    expect(runButtons[0]).toBeDisabled();
    expect(runButtons[1]).toBeEnabled();
    await user.click(runButtons[1]!);
    expect(await screen.findByText('Checked 2 pages — 1 match found')).toBeVisible();
    expect(
      fetchMock.mock.calls.some(
        ([url, init]) =>
          String(url).endsWith('/api/v1/watch-rules/3/run') && init?.method === 'POST',
      ),
    ).toBe(true);

    // Resume auto-paused rule.
    await user.click(screen.getByRole('button', { name: 'Resume' }));
    await waitFor(() =>
      expect(
        fetchMock.mock.calls.some(
          ([url, init]) =>
            String(url).endsWith('/api/v1/watch-rules/1') && init?.method === 'PATCH',
        ),
      ).toBe(true),
    );

    // Toggle Auto-Request via ToggleSwitch.
    await user.click(screen.getByRole('switch', { name: 'Auto-request for Paused Adult Rule' }));
    await waitFor(() =>
      expect(
        fetchMock.mock.calls.some(
          ([url, init]) =>
            String(url).endsWith('/api/v1/watch-rules/1') &&
            init?.method === 'PATCH' &&
            String(init.body).includes('"autoRequest":true'),
        ),
      ).toBe(true),
    );

    // Create a new rule using modal + SearchableSelect.
    await user.click(screen.getByRole('button', { name: 'New Rule' }));
    await user.type(screen.getByLabelText('Rule Name'), 'New Release Rule');
    await user.click(screen.getByRole('button', { name: 'Extension' }));
    await user.click(screen.getByRole('option', { name: /AniList/i }));
    await user.type(screen.getByLabelText('Search Query'), 'fantasy');
    await user.click(screen.getByRole('switch', { name: 'Include 18+ results' }));
    await user.click(screen.getByRole('switch', { name: 'Auto-request new matches' }));
    await user.click(screen.getByRole('button', { name: 'Add Rule' }));
    expect(await screen.findByText('New Release Rule')).toBeVisible();

    // ConfirmDialog gates deletion.
    await user.click(screen.getByRole('button', { name: 'Delete Paused Adult Rule' }));
    expect(await screen.findByRole('dialog', { name: 'Delete Watch Rule' })).toBeVisible();
    await user.click(screen.getByRole('button', { name: 'Delete' }));
    await waitFor(() => expect(screen.queryByText('Paused Adult Rule')).not.toBeInTheDocument());
  });

  it('prefills New Rule modal from Discover Watch this search query parameters', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus());
      }
      if (url.endsWith('/api/v1/discover/providers')) {
        return Response.json({
          items: [
            {
              id: 'anilist',
              name: 'AniList',
              media: ['anime', 'manga'],
              contentRating: 'mixed',
              languages: ['en'],
              rails: [],
              showInDiscover: true,
              isBuiltin: true,
            },
          ],
        });
      }
      return Response.json({ items: [] });
    });

    renderWatchRules('/watch-rules?query=frieren&providerId=anilist&mediaType=anime');

    expect(await screen.findByRole('dialog', { name: 'New Watch Rule' })).toBeVisible();
    expect(screen.getByLabelText('Rule Name')).toHaveValue('frieren');
    expect(screen.getByLabelText('Search Query')).toHaveValue('frieren');
    expect(screen.getByLabelText('Domain')).toHaveValue('anime');
    expect(screen.getByRole('button', { name: 'Extension' })).toHaveTextContent('AniList');
  });

  it('shows error banner with retry when loading rules fails', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      if (String(input).endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus());
      }
      if (String(input).endsWith('/api/v1/discover/providers')) {
        return Response.json({ items: [] });
      }
      return Response.json(
        { error: { code: 'upstream_error', message: 'Rules service offline' } },
        { status: 502 },
      );
    });

    renderWatchRules();
    expect(await screen.findByRole('alert')).toHaveTextContent('Rules service offline');
    expect(screen.getByRole('button', { name: 'Retry' })).toBeVisible();
  });
});
