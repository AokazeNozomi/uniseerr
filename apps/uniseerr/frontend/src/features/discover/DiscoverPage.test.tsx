import { screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { makeAuthStatus, renderWithAuth, renderWithProviders } from '../../test/renderWithAuth';
import { DiscoverPage } from './DiscoverPage';
import { MediaDetailModal } from './MediaDetailModal';

function renderDiscover(effectiveAllowAdult: boolean) {
  const auth = makeAuthStatus({
    role: 'user',
    allowAdult: effectiveAllowAdult,
    effectiveAllowAdult,
  });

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
                  providerId: 'sample',
                  externalId: 'EXT000123',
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
    if (url.startsWith('/api/v1/discover/manga/sample/EXT000123')) {
      return new Response(
        JSON.stringify({
          mediaType: 'manga',
          providerId: 'sample',
          externalId: 'EXT000123',
          title: 'Marked Adult Work Updated',
          overview: 'Catalog overview.',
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

  return renderWithAuth(<DiscoverPage />);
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
    expect(request).toBeEnabled();
    await user.click(screen.getByText('FLAC Lossless Edition'));
    expect(request).toBeEnabled();
  });

  it('does not refetch releases when detail title changes and skips onClose if item switches mid-request', async () => {
    const user = userEvent.setup();
    const onClose = vi.fn();
    let releaseCalls = 0;
    let resolveRequest!: (response: Response) => void;
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      if (url.includes('/releases')) {
        releaseCalls += 1;
        return Response.json({ releases: [] });
      }
      if (url.endsWith('/api/v1/requests') && init?.method === 'POST') {
        return new Promise<Response>((resolve) => {
          resolveRequest = resolve;
        });
      }
      return Response.json({
        mediaType: 'manga',
        providerId: 'sample',
        externalId: url.includes('item-1') ? 'item-1' : 'item-2',
        title: url.includes('item-1') ? 'Updated Title One' : 'Item Two',
        isAdult: false,
      });
    });

    const { rerender, queryClient } = renderWithProviders(
      <MediaDetailModal
        item={{
          mediaType: 'manga',
          providerId: 'sample',
          externalId: 'item-1',
          title: 'Title One',
          supportsReleasePicker: true,
        }}
        effectiveAllowAdult={false}
        onClose={onClose}
      />,
    );

    expect(await screen.findByText('Updated Title One')).toBeVisible();
    await waitFor(() => expect(releaseCalls).toBe(1));

    await user.click(screen.getByRole('button', { name: 'Request' }));
    rerender(
      <MediaDetailModal
        item={{
          mediaType: 'manga',
          providerId: 'sample',
          externalId: 'item-2',
          title: 'Item Two',
          supportsReleasePicker: true,
        }}
        effectiveAllowAdult={false}
        onClose={onClose}
      />,
    );
    expect(queryClient).toBeDefined();
    resolveRequest(Response.json({ id: 'req-1' }, { status: 201 }));
    await waitFor(() => expect(screen.getByText('Requested "Updated Title One"')).toBeVisible());
    expect(onClose).not.toHaveBeenCalled();
  });

  it('shows QueryErrorBanner with Retry when discover or modal queries fail', async () => {
    const user = userEvent.setup();
    let failDiscover = true;
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = String(input);
      if (url.endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus());
      }
      if (url.startsWith('/api/v1/discover?')) {
        if (failDiscover) {
          failDiscover = false;
          return Response.json(
            { error: { code: 'upstream_error', message: 'Discover offline' } },
            { status: 502 },
          );
        }
        return Response.json({ rails: [], items: [] });
      }
      if (url.includes('/releases')) {
        return Response.json(
          { error: { code: 'upstream_error', message: 'Releases unavailable' } },
          { status: 502 },
        );
      }
      return Response.json(
        { error: { code: 'upstream_error', message: 'Detail unavailable' } },
        { status: 502 },
      );
    });

    renderWithAuth(<DiscoverPage />);
    expect(await screen.findByRole('alert')).toHaveTextContent('Discover offline');
    await user.click(screen.getByRole('button', { name: 'Retry' }));
    expect(await screen.findByText('Nothing to discover yet')).toBeVisible();

    renderWithProviders(
      <MediaDetailModal
        item={{
          mediaType: 'manga',
          providerId: 'sample',
          externalId: 'item-err',
          title: 'Error Item',
          supportsReleasePicker: true,
        }}
        effectiveAllowAdult={false}
        onClose={vi.fn()}
      />,
    );
    const alerts = await screen.findAllByRole('alert');
    expect(alerts.some((el) => el.textContent?.includes('Detail unavailable'))).toBe(true);
    expect(alerts.some((el) => el.textContent?.includes('Releases unavailable'))).toBe(true);
  });
});
