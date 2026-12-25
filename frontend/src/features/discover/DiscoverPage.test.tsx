import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router-dom';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { AuthGate } from '../../app/AuthGate';
import type { AuthStatus } from '../../core/api/types';
import { ToastProvider } from '../../core/ui/ToastProvider';
import { DiscoverPage } from './DiscoverPage';

function renderDiscover(effectiveAllowAdult: boolean) {
  const queryClient = new QueryClient({
    defaultOptions: { queries: { retry: false } },
  });
  const auth: AuthStatus = {
    initialized: true,
    authMode: 'local',
    authenticated: true,
    oidcEnabled: false,
    user: {
      id: 'u1',
      username: 'viewer',
      role: 'user',
      allowAdult: effectiveAllowAdult,
      autoApprove: false,
      quotaLimit: 10,
      enabled: true,
    },
    effectiveAllowAdult,
  };

  vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
    const url = typeof input === 'string' ? input : input.toString();
    if (url.endsWith('/api/v1/auth/status')) {
      return new Response(JSON.stringify(auth), { status: 200 });
    }
    if (url.startsWith('/api/v1/discover?')) {
      return new Response(
        JSON.stringify({
          rails: [
            {
              id: 'trending',
              title: 'Trending Now',
              items: [
                {
                  mediaType: 'manga',
                  providerId: 'dlsite',
                  externalId: 'RJ000123',
                  title: 'Marked Adult Work',
                  isAdult: true,
                  availabilityStatus: 'none',
                  supportsReleasePicker: true,
                },
              ],
            },
          ],
        }),
        { status: 200 },
      );
    }
    if (url.includes('/releases')) {
      return new Response(
        JSON.stringify({
          releases: [
            { id: 'rel-1', title: 'FLAC Lossless Edition', format: 'FLAC', sizeLabel: '420 MB' },
          ],
        }),
        { status: 200 },
      );
    }
    if (url.startsWith('/api/v1/discover/manga/dlsite/RJ000123')) {
      return new Response(
        JSON.stringify({
          mediaType: 'manga',
          providerId: 'dlsite',
          externalId: 'RJ000123',
          title: 'Marked Adult Work',
          overview: 'Catalog overview.',
          fulfillmentUnavailable: 'Original files are unavailable.',
          isAdult: true,
          mediaServerLinks: [{ label: 'Open in Komga', service: 'komga', url: 'https://komga.example.com/series/1' }],
        }),
        { status: 200 },
      );
    }
    if (url.startsWith('/api/v1/search?')) {
      return new Response(JSON.stringify({ items: [] }), { status: 200 });
    }
    return new Response(JSON.stringify({ ok: true }), { status: 200 });
  });

  return render(
    <QueryClientProvider client={queryClient}>
      <ToastProvider>
        <MemoryRouter>
          <AuthGate>
            <DiscoverPage />
          </AuthGate>
        </MemoryRouter>
      </ToastProvider>
    </QueryClientProvider>,
  );
}

describe('DiscoverPage & AdultPolicy gating', () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  it('hides 18+ badges when effectiveAllowAdult is false', async () => {
    renderDiscover(false);
    expect(await screen.findByText('Marked Adult Work')).toBeInTheDocument();
    expect(screen.queryByText('18+')).not.toBeInTheDocument();
  });

  it('shows 18+ badge when effectiveAllowAdult is true and opens detail modal with releases and deep link', async () => {
    const user = userEvent.setup();
    renderDiscover(true);

    const cardTitle = await screen.findByText('Marked Adult Work');
    expect(screen.getByText('18+')).toBeInTheDocument();

    await user.click(cardTitle);
    expect(await screen.findByText('FLAC Lossless Edition')).toBeInTheDocument();
    expect(screen.getByRole('link', { name: 'Open in Komga' })).toHaveAttribute(
      'href',
      'https://komga.example.com/series/1',
    );
    const request = screen.getByRole('button', { name: 'Request' });
    expect(await screen.findByText(/Original files are unavailable/)).toBeInTheDocument();
    expect(request).toBeDisabled();
    await user.click(screen.getByText('FLAC Lossless Edition'));
    expect(request).toBeEnabled();
    await user.click(screen.getByText('FLAC Lossless Edition'));
    expect(request).toBeDisabled();
  });
});
