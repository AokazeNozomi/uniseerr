import { screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { WatchRule } from '../../core/api/types';
import { makeAuthStatus, renderWithAuth } from '../../test/renderWithAuth';
import { WatchRulesPage } from './WatchRulesPage';

describe('WatchRulesPage', () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  it('creates, resumes, and deletes watch rules with adult gating', async () => {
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
    ];
    const auth = makeAuthStatus({ role: 'user', allowAdult: true });

    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(auth);
      }
      if (url.endsWith('/api/v1/watch-rules') && init?.method === 'POST') {
        const body = JSON.parse(String(init.body)) as Omit<WatchRule, 'id' | 'enabled' | 'autoPaused'>;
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
        rules = rules.map((rule) =>
          rule.id === '1' ? { ...rule, ...patch } : rule,
        );
        return Response.json(rules[0]);
      }
      if (url.endsWith('/api/v1/watch-rules/1') && init?.method === 'DELETE') {
        rules = rules.filter((rule) => rule.id !== '1');
        return new Response(null, { status: 204 });
      }
      return Response.json({ items: rules });
    });

    renderWithAuth(<WatchRulesPage />);
    expect(await screen.findByText('Paused Adult Rule')).toBeVisible();
    expect(screen.getByText('Auto-Paused')).toBeVisible();

    await user.click(screen.getByRole('button', { name: 'Resume' }));
    await waitFor(() =>
      expect(
        fetchMock.mock.calls.some(
          ([url, init]) =>
            String(url).endsWith('/api/v1/watch-rules/1') && init?.method === 'PATCH',
        ),
      ).toBe(true),
    );

    await user.type(screen.getByLabelText('Rule Name'), 'New Release Rule');
    await user.type(screen.getByLabelText('Provider'), 'anilist');
    await user.type(screen.getByLabelText('Search Query'), 'fantasy');
    await user.click(screen.getByLabelText('Include 18+ results'));
    await user.click(screen.getByLabelText('Auto-request new matches'));
    await user.click(screen.getByRole('button', { name: 'Add Rule' }));

    expect(await screen.findByText('New Release Rule')).toBeVisible();
    expect(screen.getByText('Auto-Request')).toBeVisible();

    await user.click(screen.getByRole('button', { name: 'Enable Auto-Request' }));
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

    await user.click(screen.getByRole('button', { name: 'Delete Paused Adult Rule' }));
    await waitFor(() => expect(screen.queryByText('Paused Adult Rule')).not.toBeInTheDocument());
  });

  it('shows error banner with retry when loading rules fails', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      if (String(input).endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus());
      }
      return Response.json(
        { error: { code: 'upstream_error', message: 'Rules service offline' } },
        { status: 502 },
      );
    });

    renderWithAuth(<WatchRulesPage />);
    expect(await screen.findByRole('alert')).toHaveTextContent('Rules service offline');
    expect(screen.getByRole('button', { name: 'Retry' })).toBeVisible();
  });
});
