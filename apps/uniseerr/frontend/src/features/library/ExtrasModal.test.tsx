import { screen } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { LibraryItem } from '../../core/api/types';
import { renderWithProviders } from '../../test/renderWithAuth';
import { ExtrasModal } from './ExtrasModal';

const sampleItem: LibraryItem = {
  id: 'audio:sample:100',
  mediaType: 'audio',
  providerId: 'sample',
  externalId: '100',
  title: 'Sample Audio Work',
};

describe('ExtrasModal', () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  it('renders proxied image and file extras safely and blocks javascript URLs', async () => {
    vi.spyOn(globalThis, 'fetch').mockResolvedValue(
      Response.json({
        items: [
          {
            id: 'art-1',
            title: 'Cover Booklet',
            kind: 'image',
            mimeType: 'image/png',
            url: '/api/v1/library/audio/sample/100/extras/file?id=art-1',
          },
          {
            id: 'pdf-1',
            title: 'Script PDF',
            kind: 'document',
            url: 'javascript:alert(1)',
          },
        ],
      }),
    );

    renderWithProviders(<ExtrasModal item={sampleItem} onClose={vi.fn()} />);
    expect(await screen.findByText('Cover Booklet')).toBeVisible();
    expect(screen.getByRole('img', { name: 'Cover Booklet' })).toBeVisible();
    expect(screen.getAllByRole('link', { name: 'Open' })).toHaveLength(1);
  });

  it('shows empty state when no extras are returned', async () => {
    vi.spyOn(globalThis, 'fetch').mockResolvedValue(Response.json({ items: [] }));

    renderWithProviders(<ExtrasModal item={sampleItem} onClose={vi.fn()} />);
    expect(await screen.findByText('No extras available')).toBeVisible();
  });

  it('shows error banner with retry on fetch failure', async () => {
    vi.spyOn(globalThis, 'fetch').mockResolvedValue(
      Response.json(
        { error: { code: 'upstream_error', message: 'Extras unavailable' } },
        { status: 502 },
      ),
    );

    renderWithProviders(<ExtrasModal item={sampleItem} onClose={vi.fn()} />);
    expect(await screen.findByRole('alert')).toHaveTextContent('Extras unavailable');
    expect(screen.getByRole('button', { name: 'Retry' })).toBeVisible();
  });
});
