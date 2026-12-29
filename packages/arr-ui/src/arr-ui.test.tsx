import { focusManager, QueryClient } from '@tanstack/react-query';
import { act, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { BookOpen } from 'lucide-react';
import { Navigate } from 'react-router-dom';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ARR_UNAUTHORIZED_EVENT, arrRequestJson, createArrBaseApi } from './api';
import { ArrAppShell } from './AppShell';
import { ArrSettingsShell } from './ArrSettingsShell';
import { ArrAuthView } from './AuthView';
import { ArrBrowseView } from './BrowseView';
import { BrowseDetailModal } from './BrowseDetailModal';
import { ExtensionSettingsModal } from './ExtensionSettingsModal';
import { ExtensionTrustModal } from './ExtensionTrustModal';
import { ApiError, isSafeHttpOrRelativeUrl, requestJson } from './http';
import { runWithConcurrency, useDebouncedState } from './index';
import { Layout } from './Layout';
import * as primitives from './primitives';
import { ProwlarrReleaseSearchPanel } from './ProwlarrReleaseSearchPanel';
import { arrQueryKeys, resetArrSessionQueries } from './queries';
import { ArrQueueView } from './QueueView';
import { SearchableSelect } from './SearchableSelect';
import { createMockArrApi, createTestQueryClient, renderWithProviders } from './test/renderWithProviders';
import { ToastProvider, useToast } from './Toast';
import { ImageLightbox, Modal } from './ui';

beforeEach(() => {
  window.localStorage.clear();
});

afterEach(() => {
  focusManager.setFocused(undefined);
  vi.useRealTimers();
  vi.restoreAllMocks();
});

describe('Modal', () => {
  it('links aria-labelledby to the title and guards backdrop drag-out', () => {
    const onClose = vi.fn();
    render(
      <Modal title="Extension Details" onClose={onClose}>
        <button type="button">Inside</button>
      </Modal>,
    );

    const dialog = screen.getByRole('dialog');
    const heading = screen.getByRole('heading', { name: 'Extension Details' });
    expect(dialog).toHaveAttribute('aria-labelledby', heading.id);

    fireEvent.mouseDown(screen.getByRole('button', { name: 'Inside' }));
    fireEvent.mouseUp(dialog);
    expect(onClose).not.toHaveBeenCalled();

    fireEvent.mouseDown(dialog);
    fireEvent.mouseUp(dialog);
    expect(onClose).toHaveBeenCalledTimes(1);
  });

  it('moves focus inside on open, traps Tab/Shift+Tab, and restores focus on close', () => {
    const onClose = vi.fn();
    function Harness({ open }: { open: boolean }) {
      return (
        <div>
          <button type="button">Launcher</button>
          {open ? (
            <Modal title="Focus Trap" onClose={onClose}>
              <button type="button">First</button>
              <button type="button">Last</button>
            </Modal>
          ) : null}
        </div>
      );
    }

    const { rerender } = render(<Harness open={false} />);
    const launcher = screen.getByRole('button', { name: 'Launcher' });
    launcher.focus();
    expect(launcher).toHaveFocus();

    rerender(<Harness open />);
    const closeButton = screen.getByRole('button', { name: 'Close modal' });
    const lastButton = screen.getByRole('button', { name: 'Last' });
    expect(closeButton).toHaveFocus();

    fireEvent.keyDown(window, { key: 'Tab', shiftKey: true });
    expect(lastButton).toHaveFocus();

    fireEvent.keyDown(window, { key: 'Tab' });
    expect(closeButton).toHaveFocus();

    rerender(<Harness open={false} />);
    expect(launcher).toHaveFocus();
  });

  it('blocks Escape, backdrop click, and close button when dismissible is false', () => {
    const onClose = vi.fn();
    render(
      <Modal title="Busy Modal" onClose={onClose} dismissible={false}>
        <button type="button">Action</button>
      </Modal>,
    );

    const dialog = screen.getByRole('dialog');
    const closeButton = screen.getByRole('button', { name: 'Close modal' });
    expect(closeButton).toBeDisabled();

    fireEvent.keyDown(window, { key: 'Escape' });
    fireEvent.mouseDown(dialog);
    fireEvent.mouseUp(dialog);
    fireEvent.click(closeButton);

    expect(onClose).not.toHaveBeenCalled();
  });
});

describe('ArrAuthView', () => {
  it('clears form fields and errors when mode changes', async () => {
    const onSubmitSetup = vi.fn().mockRejectedValue(new Error('Setup failed'));
    const onSubmitLogin = vi.fn();
    const { rerender } = render(
      <ArrAuthView
        appName="Inkarr"
        libraryNoun="manga"
        AppIcon={BookOpen}
        mode="setup"
        onSubmitSetup={onSubmitSetup}
        onSubmitLogin={onSubmitLogin}
        onAuthenticated={vi.fn()}
        formatError={(caught) => (caught instanceof Error ? caught.message : 'Failed')}
      />,
    );

    fireEvent.change(screen.getByLabelText('Username'), { target: { value: 'alice' } });
    fireEvent.change(screen.getByLabelText('Password'), { target: { value: 'supersecret123' } });
    fireEvent.change(screen.getByLabelText('Confirm password'), {
      target: { value: 'supersecret123' },
    });
    fireEvent.click(screen.getByRole('button', { name: 'Create admin account' }));
    await waitFor(() => expect(screen.getByRole('alert')).toHaveTextContent('Setup failed'));

    rerender(
      <ArrAuthView
        appName="Inkarr"
        libraryNoun="manga"
        AppIcon={BookOpen}
        mode="login"
        onSubmitSetup={onSubmitSetup}
        onSubmitLogin={onSubmitLogin}
        onAuthenticated={vi.fn()}
        formatError={(caught) => (caught instanceof Error ? caught.message : 'Failed')}
      />,
    );

    expect(screen.getByLabelText('Username')).toHaveValue('');
    expect(screen.getByLabelText('Password')).toHaveValue('');
    expect(screen.queryByRole('alert')).not.toBeInTheDocument();
  });
});

describe('Layout', () => {
  it('renders NavLink anchors with real hrefs, aria-current="page", widened container, and nav counts', async () => {
    const { router } = renderWithProviders(
      <Layout
        appName="Phonarr"
        AppIcon={BookOpen}
        accent="amber"
        queueCount={4}
        reviewCount={1}
        username="admin"
        onLogout={vi.fn()}
      >
        <div>Body</div>
      </Layout>,
      { initialEntries: ['/queue'] },
    );

    expect(screen.queryByText('Beta')).not.toBeInTheDocument();
    expect(screen.getByRole('main')).toHaveClass('max-w-[1600px]');
    const queueLinks = screen.getAllByRole('link', { name: /Queue/ });
    for (const link of queueLinks) {
      expect(link).toHaveAttribute('href', '/queue');
      expect(link).toHaveAttribute('aria-current', 'page');
      expect(link).toHaveTextContent('4');
    }
    const extensionsLink = screen.getAllByRole('link', { name: /Extensions/ })[0];
    expect(extensionsLink).toHaveAttribute('href', '/extensions');
    expect(extensionsLink).toHaveTextContent('1');
    const settingsLink = screen.getAllByRole('link', { name: 'Settings' })[0];
    expect(settingsLink).toHaveAttribute('href', '/settings');
    expect(settingsLink).not.toHaveAttribute('aria-current');
    fireEvent.click(settingsLink);
    await waitFor(() => expect(router.state.location.pathname).toBe('/settings'));
    expect(settingsLink).toHaveAttribute('aria-current', 'page');
  });
});

describe('requestJson & arrRequestJson', () => {
  it('reads JSON error body once and throws ApiError with status, message, and code', async () => {
    const textSpy = vi.fn().mockResolvedValue(
      JSON.stringify({ error: { code: 'TRUST_GATE', message: 'Extension digest mismatch' } }),
    );
    vi.spyOn(globalThis, 'fetch').mockResolvedValue({
      ok: false,
      status: 403,
      text: textSpy,
    } as unknown as Response);

    await expect(
      requestJson('/api/v1/extensions/test/approve', { method: 'POST' }),
    ).rejects.toMatchObject({
      name: 'ApiError',
      status: 403,
      code: 'TRUST_GATE',
      message: 'Extension digest mismatch',
    });
    expect(textSpy).toHaveBeenCalledTimes(1);
  });

  it('falls back to plain text error body via a single read', async () => {
    const textSpy = vi.fn().mockResolvedValue('Bad Gateway');
    vi.spyOn(globalThis, 'fetch').mockResolvedValue({
      ok: false,
      status: 502,
      text: textSpy,
    } as unknown as Response);

    let caught: unknown;
    try {
      await requestJson('/api/v1/queue');
    } catch (error) {
      caught = error;
    }
    expect(caught).toBeInstanceOf(ApiError);
    expect(caught).toMatchObject({ status: 502, message: 'Bad Gateway' });
    expect(textSpy).toHaveBeenCalledTimes(1);
  });

  it('dispatches arr:unauthorized on 401 outside /api/v1/auth/* and skips auth endpoints', async () => {
    const listener = vi.fn();
    window.addEventListener(ARR_UNAUTHORIZED_EVENT, listener);
    try {
      vi.spyOn(globalThis, 'fetch').mockImplementation(
        async () =>
          new Response(JSON.stringify({ error: 'Unauthorized' }), {
            status: 401,
            headers: { 'Content-Type': 'application/json' },
          }),
      );

      await expect(arrRequestJson('/api/v1/auth/status')).rejects.toMatchObject({ status: 401 });
      await expect(arrRequestJson('/api/v1/auth/login', { method: 'POST' })).rejects.toMatchObject({
        status: 401,
      });
      expect(listener).not.toHaveBeenCalled();

      await expect(arrRequestJson('/api/v1/library')).rejects.toMatchObject({ status: 401 });
      expect(listener).toHaveBeenCalledTimes(1);
    } finally {
      window.removeEventListener(ARR_UNAUTHORIZED_EVENT, listener);
    }
  });
});

describe('isSafeHttpOrRelativeUrl', () => {
  it('allows safe relative paths and http(s) URLs while rejecting backslash protocol-relative URLs', () => {
    expect(isSafeHttpOrRelativeUrl('/api/v1/catalog/cover/abc')).toBe(true);
    expect(isSafeHttpOrRelativeUrl('/api/v1/covers/token/abc')).toBe(true);
    expect(isSafeHttpOrRelativeUrl('https://example.org/cover.jpg')).toBe(true);
    expect(isSafeHttpOrRelativeUrl('//evil.example/cover.jpg')).toBe(false);
    expect(isSafeHttpOrRelativeUrl('/\\evil.com')).toBe(false);
    expect(isSafeHttpOrRelativeUrl('javascript:alert(1)')).toBe(false);
  });

  it('rejects ASCII control characters and WHATWG tab/CR/LF relative URL tricks', () => {
    expect(isSafeHttpOrRelativeUrl('/\t/evil.com')).toBe(false);
    expect(isSafeHttpOrRelativeUrl('/\n/evil.com')).toBe(false);
    expect(isSafeHttpOrRelativeUrl('/\r/evil.com')).toBe(false);
    expect(isSafeHttpOrRelativeUrl('\x00')).toBe(false);
    expect(isSafeHttpOrRelativeUrl('\x1f')).toBe(false);
    expect(isSafeHttpOrRelativeUrl('/api/v1/covers/token/\x00abc')).toBe(false);
    expect(isSafeHttpOrRelativeUrl('/api/v1/covers/token/\x1fabc')).toBe(false);
    expect(isSafeHttpOrRelativeUrl('/api/v1/covers/token/\x7fabc')).toBe(false);
  });
});

describe('ArrBrowseView', () => {
  it('shows empty state with Open Extensions button navigating to /extensions when no providers are enabled', async () => {
    vi.spyOn(globalThis, 'fetch').mockResolvedValue(
      new Response(JSON.stringify({ providers: [] }), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      }),
    );

    const { router } = renderWithProviders(<ArrBrowseView appName="Phonarr" />, {
      initialEntries: ['/browse'],
    });

    expect(await screen.findByText('No enabled extensions')).toBeInTheDocument();
    fireEvent.click(screen.getByRole('button', { name: 'Open Extensions' }));
    await waitFor(() => expect(router.state.location.pathname).toBe('/extensions'));
  });

  it('defaults to first non-metadata extension, syncs ?provider=, groups dropdown, switches Popular/Latest & Table/Grid, applies aspect, derives In Library/Queued from cache, supports 1-click + Queue, and hides raw externalId', async () => {
    const capturedBodies: unknown[] = [];
    const requestedUrls: string[] = [];
    const createdRequests: Array<{ remoteRequestId: string; libraryExternalId: string; status: string }> = [
      { remoteRequestId: 'req-2', libraryExternalId: 'source-a:RAW-ID-2', status: 'queued' },
    ];

    const api = createMockArrApi({
      getLibrary: vi.fn().mockResolvedValue([
        { id: 'RAW-ID-1', providerId: 'source-a' },
      ]),
      getQueue: vi.fn().mockResolvedValue([]),
      getRequests: vi.fn().mockImplementation(async () =>
        createdRequests.map((req) => ({
          id: req.remoteRequestId,
          title: req.remoteRequestId,
          workCode: req.libraryExternalId,
          status: req.status,
        })),
      ),
    });

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      requestedUrls.push(url);
      if (url === '/api/v1/system/status') {
        return new Response(
          JSON.stringify({
            providers: [
              { id: 'anilist', name: 'AniList', enabled: true, ecosystem: 'metadata' },
              { id: 'source-a', name: 'Source A', enabled: true, ecosystem: 'aidoku' },
            ],
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }
      if (url.startsWith('/api/v1/catalog/browse?providerId=source-a')) {
        return new Response(
          JSON.stringify({
            items: [
              {
                providerId: 'source-a',
                externalId: 'RAW-ID-1',
                title: 'Library Item',
                contentRating: 'safe',
                coverRef: 'cover-1',
              },
              {
                providerId: 'source-a',
                externalId: 'RAW-ID-2',
                title: 'Queued Item',
                contentRating: 'safe',
                coverRef: 'cover-2',
              },
              {
                providerId: 'source-a',
                externalId: 'RAW-ID-3',
                title: 'Fresh Item',
                contentRating: 'adult',
                coverRef: 'cover-3',
              },
            ],
            hasMore: false,
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }
      if (url === '/api/v1/requests' && init?.method === 'POST') {
        const body = JSON.parse(String(init.body)) as { providerId: string; externalId: string };
        capturedBodies.push(body);
        createdRequests.push({
          remoteRequestId: 'req-fresh',
          libraryExternalId: `${body.providerId}:${body.externalId}`,
          status: 'queued',
        });
        return new Response(JSON.stringify({ remoteRequestId: 'req-fresh' }), {
          status: 202,
          headers: { 'Content-Type': 'application/json' },
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    const { router } = renderWithProviders(
      <ArrBrowseView appName="Inkarr" aspect="portrait" />,
      {
        api,
        initialEntries: ['/browse'],
        authStatus: { initialized: true, authenticated: true, username: 'alice' },
      },
    );

    expect(await screen.findByText('Fresh Item')).toBeInTheDocument();
    expect(router.state.location.search).toBe('?provider=source-a');
    expect(screen.getByText('In Library', { selector: 'span' })).toBeInTheDocument();
    expect(screen.getByText('Queued', { selector: 'span' })).toBeInTheDocument();

    expect(screen.queryByText('RAW-ID-1')).not.toBeInTheDocument();
    expect(screen.queryByText('RAW-ID-3')).not.toBeInTheDocument();

    const coverImg = screen.getByRole('img', { name: 'Fresh Item' });
    expect(coverImg.parentElement).toHaveClass('aspect-[2/3]');

    fireEvent.click(screen.getByRole('button', { name: 'Provider' }));
    const listbox = screen.getByRole('listbox', { name: 'Provider' });
    const headers = within(listbox)
      .getAllByRole('presentation')
      .map((el) => el.textContent);
    expect(headers).toEqual(['Downloadable', 'Metadata Only']);
    fireEvent.keyDown(screen.getByRole('combobox', { name: 'Search Provider' }), {
      key: 'Escape',
    });

    fireEvent.click(screen.getByRole('button', { name: 'Latest' }));
    await waitFor(() =>
      expect(requestedUrls.some((url) => url.includes('sort=latest'))).toBe(true),
    );

    fireEvent.click(await screen.findByRole('button', { name: 'Queue Fresh Item' }));
    await waitFor(() =>
      expect(capturedBodies[0]).toMatchObject({
        providerId: 'source-a',
        externalId: 'RAW-ID-3',
        title: 'Fresh Item',
        options: { isAdult: true },
      }),
    );
    expect(await screen.findByRole('status')).toHaveTextContent('Queued "Fresh Item".');

    fireEvent.click(screen.getByRole('button', { name: 'Table view' }));
    expect(screen.getByRole('table')).toBeInTheDocument();
    expect(screen.queryByText('RAW-ID-3')).not.toBeInTheDocument();
  });

  it('keeps Previous button visible on empty page 2, supports landscape aspect, and disables Next when hasMore is false', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/system/status') {
        return new Response(
          JSON.stringify({
            providers: [{ id: 'ext-1', name: 'Source One', enabled: true }],
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }
      if (url.includes('page=1')) {
        return new Response(
          JSON.stringify({
            items: [
              {
                providerId: 'ext-1',
                externalId: 'A',
                title: 'Page One Item',
                contentRating: 'safe',
                coverRef: 'opaque-1',
              },
            ],
            hasMore: true,
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }
      if (url.includes('page=2')) {
        return new Response(JSON.stringify({ items: [], hasMore: false }), {
          status: 200,
          headers: { 'Content-Type': 'application/json' },
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    renderWithProviders(<ArrBrowseView appName="Phonarr" aspect="landscape" />, {
      initialEntries: ['/browse'],
    });
    const img = await screen.findByRole('img', { name: 'Page One Item' });
    expect(img.parentElement).toHaveClass('aspect-[4/3]');

    fireEvent.click(screen.getByRole('button', { name: 'Next' }));
    expect(await screen.findByText(/No catalog items found/)).toBeInTheDocument();

    const previousButton = screen.getByRole('button', { name: 'Previous' });
    const nextButton = screen.getByRole('button', { name: 'Next' });
    expect(previousButton).toBeEnabled();
    expect(nextButton).toBeDisabled();

    fireEvent.click(previousButton);
    expect(await screen.findByText('Page One Item')).toBeInTheDocument();
  });

  it('ignores out-of-order stale browse responses when switching providers', async () => {
    let resolveSlowFirst!: (response: Response) => void;
    const slowFirstPromise = new Promise<Response>((resolve) => {
      resolveSlowFirst = resolve;
    });

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/system/status') {
        return new Response(
          JSON.stringify({
            providers: [
              { id: 'slow-ext', name: 'Slow Provider', enabled: true },
              { id: 'fast-ext', name: 'Fast Provider', enabled: true },
            ],
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }
      if (url.includes('providerId=slow-ext')) {
        return slowFirstPromise;
      }
      if (url.includes('providerId=fast-ext')) {
        return new Response(
          JSON.stringify({
            items: [
              {
                providerId: 'fast-ext',
                externalId: 'F-1',
                title: 'Fast Result',
                contentRating: 'safe',
              },
            ],
            hasMore: false,
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    renderWithProviders(<ArrBrowseView appName="Inkarr" />, { initialEntries: ['/browse'] });
    const providerTrigger = await screen.findByRole('button', { name: 'Provider' });
    fireEvent.click(providerTrigger);
    fireEvent.click(screen.getByRole('option', { name: 'Fast Provider' }));

    expect(await screen.findByText('Fast Result')).toBeInTheDocument();

    resolveSlowFirst(
      new Response(
        JSON.stringify({
          items: [
            {
              providerId: 'slow-ext',
              externalId: 'S-1',
              title: 'Stale Slow Result',
              contentRating: 'safe',
            },
          ],
        }),
        { status: 200, headers: { 'Content-Type': 'application/json' } },
      ),
    );

    await waitFor(() => {
      expect(screen.getByText('Fast Result')).toBeInTheDocument();
      expect(screen.queryByText('Stale Slow Result')).not.toBeInTheDocument();
    });
  });

  it('renders detail load and download errors inside the modal, uses rose badge for adult ratings, and forwards tags', async () => {
    let failDetail = true;
    let capturedBody: unknown = null;
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/system/status') {
        return new Response(
          JSON.stringify({ providers: [{ id: 'ext-1', name: 'Source One', enabled: true }] }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }
      if (url.startsWith('/api/v1/catalog/browse')) {
        return new Response(
          JSON.stringify({
            items: [
              {
                providerId: 'ext-1',
                externalId: 'W-1',
                title: 'Sample Work',
                contentRating: 'adult',
              },
            ],
            hasMore: false,
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }
      if (url === '/api/v1/catalog/ext-1/W-1') {
        if (failDetail) {
          return new Response(JSON.stringify({ error: 'Upstream unavailable' }), {
            status: 502,
            headers: { 'Content-Type': 'application/json' },
          });
        }
        return new Response(
          JSON.stringify({
            providerId: 'ext-1',
            externalId: 'W-1',
            title: 'Sample Work',
            contentRating: 'adult',
            creators: ['Author A'],
            tags: ['slice-of-life'],
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }
      if (url === '/api/v1/requests' && init?.method === 'POST') {
        capturedBody = JSON.parse(String(init.body));
        return new Response(JSON.stringify({ error: 'Queue is full' }), {
          status: 503,
          headers: { 'Content-Type': 'application/json' },
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    renderWithProviders(<ArrBrowseView appName="Inkarr" />, {
      initialEntries: ['/browse'],
      authStatus: { initialized: true, authenticated: true, username: 'bob' },
    });
    fireEvent.click(await screen.findByText('Sample Work'));

    const firstDialog = screen.getByRole('dialog');
    expect(await within(firstDialog).findByRole('alert')).toHaveTextContent('Upstream unavailable');
    fireEvent.click(within(firstDialog).getByRole('button', { name: 'Close' }));

    failDetail = false;
    fireEvent.click(screen.getByText('Sample Work'));
    const secondDialog = screen.getByRole('dialog');
    const adultBadge = await within(secondDialog).findByText('adult');
    expect(adultBadge.className).toContain('rose');

    fireEvent.click(within(secondDialog).getByRole('button', { name: 'Download' }));

    expect(await within(secondDialog).findByRole('alert')).toHaveTextContent('Queue is full');
    expect(capturedBody).toEqual({
      providerId: 'ext-1',
      externalId: 'W-1',
      title: 'Sample Work',
      requestedBy: 'bob',
      translate: false,
      creators: ['Author A'],
      tags: ['slice-of-life'],
      options: { isAdult: true },
    });
  });

  it('sends translate: false by default and translate: true when Needs translation (KeigoSub) is checked', async () => {
    const capturedBodies: Array<Record<string, unknown>> = [];
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/system/status') {
        return new Response(
          JSON.stringify({
            providers: [{ id: 'ext-1', name: 'Source One', enabled: true, ecosystem: 'aidoku' }],
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }
      if (url.startsWith('/api/v1/catalog/browse')) {
        return new Response(
          JSON.stringify({
            items: [
              {
                providerId: 'ext-1',
                externalId: 'W-1',
                title: 'Untranslated Work',
                contentRating: 'safe',
              },
              {
                providerId: 'ext-1',
                externalId: 'W-2',
                title: 'Translated Work',
                contentRating: 'safe',
              },
            ],
            hasMore: false,
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }
      if (url === '/api/v1/requests' && init?.method === 'POST') {
        capturedBodies.push(JSON.parse(String(init.body)));
        return new Response(JSON.stringify({ remoteRequestId: 'req-tr' }), {
          status: 202,
          headers: { 'Content-Type': 'application/json' },
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    renderWithProviders(<ArrBrowseView appName="Inkarr" />, {
      initialEntries: ['/browse'],
      authStatus: { initialized: true, authenticated: true, username: 'alice' },
    });

    expect(await screen.findByText('Untranslated Work')).toBeInTheDocument();
    const translateCheckbox = screen.getByLabelText('Needs translation (KeigoSub)');
    expect(translateCheckbox).not.toBeChecked();

    fireEvent.click(screen.getByRole('button', { name: 'Queue Untranslated Work' }));
    await waitFor(() =>
      expect(capturedBodies[0]).toMatchObject({
        externalId: 'W-1',
        translate: false,
      }),
    );

    fireEvent.click(translateCheckbox);
    expect(translateCheckbox).toBeChecked();
    fireEvent.click(screen.getByRole('button', { name: 'Queue Translated Work' }));
    await waitFor(() =>
      expect(capturedBodies[1]).toMatchObject({
        externalId: 'W-2',
        translate: true,
      }),
    );
    await waitFor(() => expect(translateCheckbox).not.toBeChecked());
  });

  it('resets Needs translation (KeigoSub) on provider switch, URL change, modal close, and modal Download while sending translate: true', async () => {
    const capturedBodies: Array<Record<string, unknown>> = [];
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/system/status') {
        return new Response(
          JSON.stringify({
            providers: [
              { id: 'ext-1', name: 'Source One', enabled: true, ecosystem: 'aidoku' },
              { id: 'ext-2', name: 'Source Two', enabled: true, ecosystem: 'aidoku' },
            ],
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }
      if (url.startsWith('/api/v1/catalog/browse')) {
        const providerId = new URL(url, 'http://localhost').searchParams.get('providerId') ?? 'ext-1';
        return new Response(
          JSON.stringify({
            items: [
              {
                providerId,
                externalId: `${providerId}-W1`,
                title: `Work ${providerId}`,
                contentRating: 'safe',
              },
            ],
            hasMore: false,
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }
      if (url === '/api/v1/catalog/ext-1/ext-1-W1') {
        return new Response(
          JSON.stringify({
            providerId: 'ext-1',
            externalId: 'ext-1-W1',
            title: 'Work ext-1',
            contentRating: 'safe',
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }
      if (url === '/api/v1/requests' && init?.method === 'POST') {
        capturedBodies.push(JSON.parse(String(init.body)));
        return new Response(JSON.stringify({ remoteRequestId: 'req-modal-tr' }), {
          status: 202,
          headers: { 'Content-Type': 'application/json' },
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    const { router } = renderWithProviders(<ArrBrowseView appName="Inkarr" />, {
      initialEntries: ['/browse'],
      authStatus: { initialized: true, authenticated: true, username: 'alice' },
    });

    expect(await screen.findByText('Work ext-1')).toBeInTheDocument();
    const translateCheckbox = screen.getByLabelText('Needs translation (KeigoSub)');

    fireEvent.click(translateCheckbox);
    expect(translateCheckbox).toBeChecked();
    fireEvent.click(screen.getByRole('button', { name: 'Provider' }));
    fireEvent.click(screen.getByRole('option', { name: 'Source Two' }));
    expect(await screen.findByText('Work ext-2')).toBeInTheDocument();
    expect(translateCheckbox).not.toBeChecked();

    fireEvent.click(translateCheckbox);
    expect(translateCheckbox).toBeChecked();
    await act(async () => {
      await router.navigate('/browse?provider=ext-1');
    });
    expect(await screen.findByText('Work ext-1')).toBeInTheDocument();
    expect(translateCheckbox).not.toBeChecked();

    fireEvent.click(translateCheckbox);
    expect(translateCheckbox).toBeChecked();
    fireEvent.click(screen.getByText('Work ext-1'));
    const firstDialog = screen.getByRole('dialog');
    fireEvent.click(await within(firstDialog).findByRole('button', { name: 'Close' }));
    expect(translateCheckbox).not.toBeChecked();

    fireEvent.click(translateCheckbox);
    expect(translateCheckbox).toBeChecked();
    fireEvent.click(screen.getByText('Work ext-1'));
    const secondDialog = screen.getByRole('dialog');
    fireEvent.click(await within(secondDialog).findByRole('button', { name: 'Download' }));
    await waitFor(() =>
      expect(capturedBodies[0]).toMatchObject({
        externalId: 'ext-1-W1',
        translate: true,
      }),
    );
    await waitFor(() => expect(translateCheckbox).not.toBeChecked());
  });

  it('ignores stale in-flight download resolution when switching items or closing modal', async () => {
    let resolveFirstRequest!: (response: Response) => void;
    let rejectSecondRequest!: (error: Error) => void;
    let postCount = 0;
    const queuedItems: Array<{ id: string; title: string; kind: string; status: string; mediaKey: string }> = [];

    const api = createMockArrApi({
      getQueue: vi.fn().mockImplementation(async () => [...queuedItems]),
      getRequests: vi.fn().mockResolvedValue([]),
    });

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/system/status') {
        return new Response(
          JSON.stringify({ providers: [{ id: 'ext-1', name: 'Source One', enabled: true }] }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }
      if (url.startsWith('/api/v1/catalog/browse')) {
        return new Response(
          JSON.stringify({
            items: [
              { providerId: 'ext-1', externalId: 'A', title: 'Item A', contentRating: 'safe' },
              { providerId: 'ext-1', externalId: 'B', title: 'Item B', contentRating: 'safe' },
            ],
            hasMore: false,
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }
      if (url === '/api/v1/catalog/ext-1/A') {
        return new Response(
          JSON.stringify({
            providerId: 'ext-1',
            externalId: 'A',
            title: 'Item A',
            contentRating: 'safe',
            description: 'Details A',
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }
      if (url === '/api/v1/catalog/ext-1/B') {
        return new Response(
          JSON.stringify({
            providerId: 'ext-1',
            externalId: 'B',
            title: 'Item B',
            contentRating: 'safe',
            description: 'Details B',
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }
      if (url === '/api/v1/requests' && init?.method === 'POST') {
        postCount += 1;
        if (postCount === 1) {
          return new Promise<Response>((resolve) => {
            resolveFirstRequest = (response) => {
              queuedItems.push({
                id: 'job-a',
                title: 'Item A',
                kind: 'fulfill_request',
                status: 'queued',
                mediaKey: 'ext-1:A',
              });
              resolve(response);
            };
          });
        }
        return new Promise<Response>((_resolve, reject) => {
          rejectSecondRequest = reject;
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    renderWithProviders(<ArrBrowseView appName="Phonarr" />, {
      api,
      initialEntries: ['/browse'],
      authStatus: { initialized: true, authenticated: true, username: 'alice' },
    });

    fireEvent.click(await screen.findByText('Item A'));
    const dialogA = screen.getByRole('dialog');
    fireEvent.click(await within(dialogA).findByRole('button', { name: 'Download' }));
    fireEvent.click(within(dialogA).getByRole('button', { name: 'Close' }));

    fireEvent.click(screen.getByText('Item B'));
    const dialogB = screen.getByRole('dialog');
    expect(await within(dialogB).findByText('Details B')).toBeInTheDocument();
    expect(within(dialogB).getByRole('button', { name: 'Download' })).toBeEnabled();

    resolveFirstRequest(
      new Response(JSON.stringify({ remoteRequestId: 'req-a' }), {
        status: 202,
        headers: { 'Content-Type': 'application/json' },
      }),
    );

    expect(await screen.findByRole('status')).toHaveTextContent('Queued "Item A" for download.');
    expect(screen.getByRole('dialog')).toBeInTheDocument();
    expect(within(screen.getByRole('dialog')).getByText('Details B')).toBeInTheDocument();

    fireEvent.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Download' }));
    fireEvent.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Close' }));

    fireEvent.click(screen.getByText('Item A'));
    const reopenedDialogA = screen.getByRole('dialog');
    expect(await within(reopenedDialogA).findByText('Details A')).toBeInTheDocument();
    await waitFor(() =>
      expect(within(reopenedDialogA).getByRole('button', { name: 'Queued' })).toBeDisabled(),
    );

    rejectSecondRequest(new ApiError(503, 'Request B failed'));
    await waitFor(() => {
      expect(screen.getByRole('dialog')).toBeInTheDocument();
      expect(within(screen.getByRole('dialog')).getByText('Details A')).toBeInTheDocument();
      expect(within(screen.getByRole('dialog')).queryByRole('alert')).not.toBeInTheDocument();
    });
  });

  it.each(['erotica', '18+'])(
    'classifies contentRating %s as isAdult: true when queuing download',
    async (contentRating) => {
      let capturedBody: unknown = null;
      vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
        const url = typeof input === 'string' ? input : input.toString();
        if (url === '/api/v1/system/status') {
          return new Response(
            JSON.stringify({ providers: [{ id: 'ext-1', name: 'Source One', enabled: true }] }),
            { status: 200, headers: { 'Content-Type': 'application/json' } },
          );
        }
        if (url.startsWith('/api/v1/catalog/browse')) {
          return new Response(
            JSON.stringify({
              items: [
                {
                  providerId: 'ext-1',
                  externalId: 'ADULT-1',
                  title: 'Adult Work',
                  contentRating,
                },
              ],
              hasMore: false,
            }),
            { status: 200, headers: { 'Content-Type': 'application/json' } },
          );
        }
        if (url === '/api/v1/catalog/ext-1/ADULT-1') {
          return new Response(
            JSON.stringify({
              providerId: 'ext-1',
              externalId: 'ADULT-1',
              title: 'Adult Work',
              contentRating,
            }),
            { status: 200, headers: { 'Content-Type': 'application/json' } },
          );
        }
        if (url === '/api/v1/requests' && init?.method === 'POST') {
          capturedBody = JSON.parse(String(init.body));
          return new Response(JSON.stringify({ remoteRequestId: 'req-adult' }), {
            status: 202,
            headers: { 'Content-Type': 'application/json' },
          });
        }
        throw new Error(`Unexpected fetch: ${url}`);
      });

      renderWithProviders(<ArrBrowseView appName="Inkarr" />, {
        initialEntries: ['/browse'],
        authStatus: { initialized: true, authenticated: true, username: 'alice' },
      });
      fireEvent.click(await screen.findByText('Adult Work'));
      const dialog = screen.getByRole('dialog');
      fireEvent.click(await within(dialog).findByRole('button', { name: 'Download' }));

      await waitFor(() =>
        expect(capturedBody).toMatchObject({
          options: { isAdult: true },
        }),
      );
    },
  );
});

describe('ExtensionSettingsModal', () => {
  it('omits untouched [REDACTED] secrets and saves added key/value pairs', async () => {
    const onSave = vi.fn().mockResolvedValue(undefined);
    render(
      <ExtensionSettingsModal
        key="sample"
        extensionName="Sample Store"
        settings={{ apiToken: '[REDACTED]', region: 'jp' }}
        saving={false}
        onSave={onSave}
        onClose={vi.fn()}
      />,
    );

    const tokenInput = screen.getByLabelText(/apiToken/);
    expect(tokenInput).toHaveAttribute('type', 'password');
    expect(tokenInput).toHaveValue('');
    expect(tokenInput).toHaveAttribute('placeholder', 'Stored (leave blank to keep)');

    fireEvent.change(screen.getByLabelText('region'), { target: { value: 'en' } });
    fireEvent.change(screen.getByLabelText('New setting key'), { target: { value: 'language' } });
    fireEvent.change(screen.getByLabelText('New setting value'), { target: { value: 'ja' } });
    fireEvent.click(screen.getByRole('button', { name: 'Add' }));
    fireEvent.click(screen.getByRole('button', { name: 'Save Settings' }));

    await waitFor(() =>
      expect(onSave).toHaveBeenCalledWith({
        region: 'en',
        language: 'ja',
      }),
    );
  });

  it('resets draft state via keyed remount when switching extensions', () => {
    const { rerender } = render(
      <ExtensionSettingsModal
        key="ext-1"
        extensionName="Ext One"
        settings={{ region: 'jp' }}
        saving={false}
        onSave={vi.fn()}
        onClose={vi.fn()}
      />,
    );

    fireEvent.change(screen.getByLabelText('region'), { target: { value: 'modified' } });
    fireEvent.change(screen.getByLabelText('New setting key'), { target: { value: 'pendingKey' } });

    rerender(
      <ExtensionSettingsModal
        key="ext-2"
        extensionName="Ext Two"
        settings={{ region: 'de' }}
        saving={false}
        onSave={vi.fn()}
        onClose={vi.fn()}
      />,
    );

    expect(screen.getByRole('heading', { name: 'Settings — Ext Two' })).toBeInTheDocument();
    expect(screen.getByLabelText('region')).toHaveValue('de');
    expect(screen.getByLabelText('New setting key')).toHaveValue('');
  });

  it('keeps draft edits and errors when rerendered with an equivalent settings object', async () => {
    const onSave = vi.fn().mockRejectedValue(new Error('Save rejected'));
    const { rerender } = render(
      <ExtensionSettingsModal
        key="ext-1"
        extensionName="Ext One"
        settings={{ region: 'jp' }}
        saving={false}
        onSave={onSave}
        onClose={vi.fn()}
      />,
    );

    fireEvent.change(screen.getByLabelText('region'), { target: { value: 'us' } });
    fireEvent.click(screen.getByRole('button', { name: 'Save Settings' }));
    await waitFor(() => expect(screen.getByRole('alert')).toHaveTextContent('Save rejected'));

    rerender(
      <ExtensionSettingsModal
        key="ext-1"
        extensionName="Ext One"
        settings={{ region: 'jp' }}
        saving={false}
        onSave={onSave}
        onClose={vi.fn()}
      />,
    );

    expect(screen.getByLabelText('region')).toHaveValue('us');
    expect(screen.getByRole('alert')).toHaveTextContent('Save rejected');
  });

  it('includes un-added new key/value on Save and closes cleanly on empty diff', async () => {
    const onSave = vi.fn().mockResolvedValue(undefined);
    const onClose = vi.fn();
    const { rerender } = render(
      <ExtensionSettingsModal
        key="ext-1"
        extensionName="Ext One"
        settings={{ region: 'jp' }}
        saving={false}
        onSave={onSave}
        onClose={onClose}
      />,
    );

    fireEvent.click(screen.getByRole('button', { name: 'Save Settings' }));
    expect(onSave).not.toHaveBeenCalled();
    expect(onClose).toHaveBeenCalledTimes(1);

    rerender(
      <ExtensionSettingsModal
        key="ext-2"
        extensionName="Ext Two"
        settings={{ region: 'jp' }}
        saving={false}
        onSave={onSave}
        onClose={onClose}
      />,
    );
    fireEvent.change(screen.getByLabelText('New setting key'), { target: { value: 'quality' } });
    fireEvent.change(screen.getByLabelText('New setting value'), { target: { value: 'high' } });
    fireEvent.click(screen.getByRole('button', { name: 'Save Settings' }));

    await waitFor(() => expect(onSave).toHaveBeenCalledWith({ quality: 'high' }));
  });

  it('preserves and parses non-string JSON values without rendering [object Object]', async () => {
    const onSave = vi.fn().mockResolvedValue(undefined);
    render(
      <ExtensionSettingsModal
        key="typed"
        extensionName="Typed Ext"
        settings={{
          retries: 3,
          enabled: true,
          headers: { 'X-Test': '1' },
        }}
        saving={false}
        onSave={onSave}
        onClose={vi.fn()}
      />,
    );

    const headersInput = screen.getByLabelText('headers');
    expect(headersInput).toHaveValue(JSON.stringify({ 'X-Test': '1' }, null, 2));
    expect(headersInput).not.toHaveValue('[object Object]');

    fireEvent.change(headersInput, { target: { value: '{bad json' } });
    fireEvent.click(screen.getByRole('button', { name: 'Save Settings' }));
    expect(await screen.findByRole('alert')).toHaveTextContent(
      'Setting "headers" must be valid JSON.',
    );
    expect(onSave).not.toHaveBeenCalled();

    fireEvent.change(screen.getByLabelText('retries'), { target: { value: '5' } });
    fireEvent.change(screen.getByLabelText('enabled'), { target: { value: 'false' } });
    fireEvent.change(headersInput, { target: { value: '{"X-Test":"2"}' } });
    fireEvent.click(screen.getByRole('button', { name: 'Save Settings' }));

    await waitFor(() =>
      expect(onSave).toHaveBeenCalledWith({
        retries: 5,
        enabled: false,
        headers: { 'X-Test': '2' },
      }),
    );
  });

  it('redacts authorization and header keys and preserves newlines for secret JSON objects', async () => {
    const onSave = vi.fn().mockResolvedValue(undefined);
    const multilineSecret = { Authorization: 'Bearer abc', 'X-Api-Key': 'secret-1' };
    render(
      <ExtensionSettingsModal
        key="header"
        extensionName="Header Ext"
        settings={{
          authorization: '[REDACTED]',
          'x-api-key': '[REDACTED]',
          passphrase: '[REDACTED]',
          private_key: '[REDACTED]',
          credential_headers: multilineSecret,
        }}
        saving={false}
        onSave={onSave}
        onClose={vi.fn()}
      />,
    );

    expect(screen.getByLabelText(/authorization/)).toHaveAttribute('type', 'password');
    expect(screen.getByLabelText(/x-api-key/)).toHaveAttribute('type', 'password');
    expect(screen.getByLabelText(/passphrase/)).toHaveAttribute('type', 'password');
    expect(screen.getByLabelText(/private_key/)).toHaveAttribute('type', 'password');

    const jsonTextarea = screen.getByLabelText('credential_headers');
    expect(jsonTextarea.tagName).toBe('TEXTAREA');
    expect(jsonTextarea).toHaveValue(JSON.stringify(multilineSecret, null, 2));
    expect((jsonTextarea as HTMLTextAreaElement).value).toContain('\n');

    const updatedJson = '{\n  "Authorization": "Bearer updated"\n}';
    fireEvent.change(jsonTextarea, { target: { value: updatedJson } });
    fireEvent.click(screen.getByRole('button', { name: 'Save Settings' }));

    await waitFor(() =>
      expect(onSave).toHaveBeenCalledWith({
        credential_headers: { Authorization: 'Bearer updated' },
      }),
    );
  });

  it('ignores form Enter submit and blocks modal dismissal while saving', () => {
    const onSave = vi.fn().mockResolvedValue(undefined);
    const onClose = vi.fn();
    render(
      <ExtensionSettingsModal
        key="saving"
        extensionName="Saving Ext"
        settings={{ region: 'jp' }}
        saving
        onSave={onSave}
        onClose={onClose}
      />,
    );

    const regionInput = screen.getByLabelText('region');
    fireEvent.change(regionInput, { target: { value: 'us' } });
    const form = regionInput.closest('form');
    expect(form).not.toBeNull();
    fireEvent.submit(form!);
    fireEvent.keyDown(window, { key: 'Escape' });

    expect(onSave).not.toHaveBeenCalled();
    expect(onClose).not.toHaveBeenCalled();
    expect(screen.getByRole('button', { name: 'Close modal' })).toBeDisabled();
  });
});

describe('ArrAppShell auth, deep links, session reset & live badges', () => {
  it('hides the Browse link when showBrowse is false', async () => {
    const api = createMockArrApi({
      getAuthStatus: vi.fn().mockResolvedValue({
        initialized: true,
        authenticated: true,
        username: 'admin',
      }),
    });

    renderWithProviders(<div />, {
      api,
      initialEntries: ['/library'],
      routes: [
        {
          path: '/',
          element: (
            <ArrAppShell
              appName="Inkarr"
              libraryNoun="manga"
              AppIcon={BookOpen}
              showBrowse={false}
            />
          ),
          children: [{ path: 'library', element: <div>Library Content</div> }],
        },
      ],
    });

    expect(await screen.findByText('Library Content')).toBeInTheDocument();
    expect(screen.queryByRole('link', { name: 'Browse' })).not.toBeInTheDocument();
  });

  it('preserves deep link location and query params after signing in', async () => {
    let authenticated = false;
    const api = createMockArrApi({
      getAuthStatus: vi.fn().mockImplementation(async () => ({
        initialized: true,
        authenticated,
        username: authenticated ? 'alice' : null,
      })),
      login: vi.fn().mockImplementation(async () => {
        authenticated = true;
        return { initialized: true, authenticated: true, username: 'alice' };
      }),
    });

    const { router } = renderWithProviders(<div />, {
      api,
      initialEntries: ['/queue?tab=history'],
      routes: [
        {
          path: '/',
          element: <ArrAppShell appName="Inkarr" libraryNoun="manga" AppIcon={BookOpen} />,
          children: [
            { path: 'library', element: <div>Library Content</div> },
            { path: 'queue', element: <div>Deep Queue History</div> },
            { path: '*', element: <Navigate to="/library" replace /> },
          ],
        },
      ],
    });

    expect(await screen.findByRole('button', { name: 'Sign in' })).toBeInTheDocument();
    fireEvent.change(screen.getByLabelText('Username'), { target: { value: 'alice' } });
    fireEvent.change(screen.getByLabelText('Password'), { target: { value: 'password-1234' } });
    fireEvent.click(screen.getByRole('button', { name: 'Sign in' }));

    expect(await screen.findByText('Deep Queue History')).toBeInTheDocument();
    expect(router.state.location.pathname).toBe('/queue');
    expect(router.state.location.search).toBe('?tab=history');
  });

  it('deduplicates concurrent arr:unauthorized resets and treats logout 401 as already signed out', async () => {
    const queryClient = createTestQueryClient();
    const cancelSpy = vi.spyOn(queryClient, 'cancelQueries');
    const removeSpy = vi.spyOn(queryClient, 'removeQueries');
    let authenticated = true;
    const getAuthStatus = vi.fn().mockImplementation(async () => ({
      initialized: true,
      authenticated,
      username: authenticated ? 'alice' : null,
    }));
    const api = createMockArrApi({
      getAuthStatus,
      logout: vi.fn().mockRejectedValue(new ApiError(401, 'Already expired')),
    });

    queryClient.setQueryData(arrQueryKeys.queue, [{ id: '1', title: 'Secret', kind: 'dl', status: 'queued' }]);

    await Promise.all([
      resetArrSessionQueries(queryClient),
      resetArrSessionQueries(queryClient),
    ]);
    expect(cancelSpy).toHaveBeenCalledTimes(1);
    expect(removeSpy).toHaveBeenCalledTimes(1);
    expect(queryClient.getQueryData(arrQueryKeys.queue)).toBeUndefined();

    queryClient.setQueryData(arrQueryKeys.authStatus, {
      initialized: true,
      authenticated: true,
      username: 'alice',
    });

    renderWithProviders(<div />, {
      api,
      queryClient,
      initialEntries: ['/library'],
      routes: [
        {
          path: '/',
          element: <ArrAppShell appName="Phonarr" libraryNoun="audio" AppIcon={BookOpen} />,
          children: [{ path: 'library', element: <div>Library Content</div> }],
        },
      ],
    });

    expect(await screen.findByText('Library Content')).toBeInTheDocument();
    authenticated = false;
    fireEvent.click(screen.getAllByRole('button', { name: /Sign out/i })[0]);
    expect(await screen.findByRole('button', { name: 'Sign in' })).toBeInTheDocument();
    expect(screen.queryByRole('alert')).not.toBeInTheDocument();
  });

  it('polls live queue badges every 3s when active and pauses when unfocused via focusManager', async () => {
    vi.useFakeTimers();
    let active = true;
    const getQueue = vi.fn().mockImplementation(async () => [
      { id: 'job-1', title: 'Active Job', kind: 'download', status: active ? 'running' : 'completed' },
    ]);
    const api = createMockArrApi({
      getAuthStatus: vi.fn().mockResolvedValue({
        initialized: true,
        authenticated: true,
        username: 'admin',
      }),
      getQueue,
      getRequests: vi.fn().mockResolvedValue([]),
      getExtensions: vi.fn().mockResolvedValue([]),
    });

    focusManager.setFocused(true);

    renderWithProviders(<div />, {
      api,
      initialEntries: ['/library'],
      routes: [
        {
          path: '/',
          element: <ArrAppShell appName="Inkarr" libraryNoun="manga" AppIcon={BookOpen} />,
          children: [{ path: 'library', element: <div>Library Content</div> }],
        },
      ],
    });

    await act(async () => {
      await vi.advanceTimersByTimeAsync(10);
    });
    expect(getQueue).toHaveBeenCalledTimes(1);
    expect(screen.getAllByRole('link', { name: /Queue/ })[0]).toHaveTextContent('1');

    await act(async () => {
      await vi.advanceTimersByTimeAsync(3000);
    });
    expect(getQueue).toHaveBeenCalledTimes(2);

    act(() => {
      focusManager.setFocused(false);
    });
    await act(async () => {
      await vi.advanceTimersByTimeAsync(6000);
    });
    expect(getQueue).toHaveBeenCalledTimes(2);

    active = false;
    await act(async () => {
      focusManager.setFocused(true);
      await vi.advanceTimersByTimeAsync(10);
    });
    expect(getQueue).toHaveBeenCalledTimes(3);

    await act(async () => {
      await vi.advanceTimersByTimeAsync(9000);
    });
    expect(getQueue).toHaveBeenCalledTimes(3);
  });

  it('fails closed to the Retry screen and clears stale authStatus when arr:unauthorized refetch returns 502', async () => {
    let authBehavior: 'authenticated' | 'error' | 'unauthenticated' = 'authenticated';
    const getAuthStatus = vi.fn().mockImplementation(async () => {
      if (authBehavior === 'error') {
        throw new ApiError(502, 'Bad Gateway');
      }
      if (authBehavior === 'unauthenticated') {
        return { initialized: true, authenticated: false, username: null };
      }
      return { initialized: true, authenticated: true, username: 'alice' };
    });
    const getQueue = vi.fn().mockResolvedValue([]);
    const api = createMockArrApi({ getAuthStatus, getQueue });

    const { queryClient } = renderWithProviders(<div />, {
      api,
      initialEntries: ['/library'],
      routes: [
        {
          path: '/',
          element: <ArrAppShell appName="Inkarr" libraryNoun="manga" AppIcon={BookOpen} />,
          children: [{ path: 'library', element: <div>Library Content</div> }],
        },
      ],
    });

    expect(await screen.findByText('Library Content')).toBeInTheDocument();
    await waitFor(() => expect(getQueue).toHaveBeenCalled());
    getQueue.mockClear();

    authBehavior = 'error';
    act(() => {
      window.dispatchEvent(new Event(ARR_UNAUTHORIZED_EVENT));
    });

    expect(await screen.findByRole('button', { name: 'Retry' })).toBeInTheDocument();
    expect(screen.queryByText('Library Content')).not.toBeInTheDocument();
    expect(screen.getByRole('alert')).toHaveTextContent('Bad Gateway');
    expect(queryClient.getQueryData(arrQueryKeys.authStatus)).toBeUndefined();
    expect(getQueue).not.toHaveBeenCalled();

    authBehavior = 'unauthenticated';
    fireEvent.click(screen.getByRole('button', { name: 'Retry' }));
    expect(await screen.findByRole('button', { name: 'Sign in' })).toBeInTheDocument();
  });
});

describe('ProwlarrReleaseSearchPanel', () => {
  it('does not retry failed searches or emit duplicate error toasts when QueryClient uses retry: 1', async () => {
    const queryClient = new QueryClient({
      defaultOptions: {
        queries: { retry: 1, retryDelay: 0 },
        mutations: { retry: false },
      },
    });
    const searchReleases = vi.fn().mockRejectedValue(new ApiError(502, 'Prowlarr unavailable'));
    const onError = vi.fn();
    const api = createMockArrApi({ searchReleases });

    renderWithProviders(
      <ProwlarrReleaseSearchPanel
        searchPlaceholder="Search"
        grabLabel="Grab"
        onError={onError}
      />,
      { api, queryClient },
    );

    fireEvent.change(screen.getByLabelText('Search releases'), { target: { value: 'album' } });
    fireEvent.click(screen.getByRole('button', { name: 'Search Releases' }));

    await waitFor(() =>
      expect(queryClient.getQueryState(['releases', 'search', 'album', 1])?.status).toBe('error'),
    );

    expect(searchReleases).toHaveBeenCalledTimes(1);
    const alerts = screen.getAllByRole('alert');
    expect(alerts).toHaveLength(1);
    expect(alerts[0]).toHaveTextContent('Prowlarr unavailable');
  });

  it('suppresses AbortError toast and onError callback when a search is superseded', async () => {
    const queryClient = new QueryClient({
      defaultOptions: {
        queries: { retry: 1, retryDelay: 0 },
        mutations: { retry: false },
      },
    });
    let firstSignal: AbortSignal | undefined;
    let firstPromiseSettled: Promise<void> | undefined;
    const searchReleases = vi.fn().mockImplementation((term: string, signal?: AbortSignal) => {
      if (term === 'first') {
        firstSignal = signal;
        const pending = new Promise<never>((_resolve, reject) => {
          signal?.addEventListener(
            'abort',
            () => {
              reject(new DOMException('The operation was aborted.', 'AbortError'));
            },
            { once: true },
          );
        });
        firstPromiseSettled = pending.catch(() => {});
        return pending;
      }
      return Promise.resolve([
        {
          id: 'rel-2',
          indexerId: 1,
          title: 'Second Result',
          indexer: 'Indexer A',
          protocol: 'torrent',
          sizeBytes: 2048,
          seeders: 5,
        },
      ]);
    });
    const onError = vi.fn();
    const api = createMockArrApi({ searchReleases });

    renderWithProviders(
      <ProwlarrReleaseSearchPanel
        searchPlaceholder="Search"
        grabLabel="Grab"
        onError={onError}
      />,
      { api, queryClient },
    );

    const input = screen.getByLabelText('Search releases');
    fireEvent.change(input, { target: { value: 'first' } });
    fireEvent.submit(input.closest('form')!);
    await waitFor(() => expect(searchReleases).toHaveBeenCalledWith('first', expect.any(AbortSignal)));

    fireEvent.change(input, { target: { value: 'second' } });
    fireEvent.submit(input.closest('form')!);

    expect(await screen.findByText('Second Result')).toBeInTheDocument();
    expect(firstSignal?.aborted).toBe(true);
    await act(async () => {
      await firstPromiseSettled;
    });

    expect(onError).not.toHaveBeenCalledWith(expect.stringMatching(/abort/i));
    expect(screen.queryByRole('alert')).not.toBeInTheDocument();
  });
});

describe('ArrQueueView', () => {
  it('tracks concurrent cancel actions independently, hides Cancel on terminal rows, and syncs tabs via URL', async () => {
    let resolveFirst!: (req: { id: string; title: string; status: string }) => void;
    let resolveSecond!: (req: { id: string; title: string; status: string }) => void;
    const cancelRequest = vi.fn().mockImplementation((id: string) => {
      if (id === 'req-1') {
        return new Promise((resolve) => {
          resolveFirst = resolve;
        });
      }
      return new Promise((resolve) => {
        resolveSecond = resolve;
      });
    });

    const api = createMockArrApi({
      getQueue: vi.fn().mockResolvedValue([]),
      getRequests: vi.fn().mockResolvedValue([
        { id: 'req-1', title: 'Request One', status: 'queued' },
        { id: 'req-2', title: 'Request Two', status: 'downloading' },
        { id: 'req-3', title: 'Done Request', status: 'completed' },
        { id: 'req-4', title: 'Failed Request', status: 'failed' },
      ]),
      cancelRequest,
    });

    const { router } = renderWithProviders(
      <ArrQueueView searchPlaceholder="Query" grabLabel="Grab" />,
      {
        api,
        initialEntries: ['/queue?tab=history'],
        authStatus: { initialized: true, authenticated: true, username: 'admin' },
      },
    );

    const cancelOne = await screen.findByRole('button', { name: 'Cancel request Request One' });
    const cancelTwo = screen.getByRole('button', { name: 'Cancel request Request Two' });
    expect(
      screen.queryByRole('button', { name: 'Cancel request Done Request' }),
    ).not.toBeInTheDocument();
    expect(
      screen.queryByRole('button', { name: 'Cancel request Failed Request' }),
    ).not.toBeInTheDocument();

    fireEvent.click(cancelOne);
    fireEvent.click(cancelTwo);
    expect(cancelOne).toBeDisabled();
    expect(cancelTwo).toBeDisabled();

    await waitFor(() => expect(cancelRequest).toHaveBeenCalledTimes(2));

    resolveFirst({ id: 'req-1', title: 'Request One', status: 'cancelled' });
    await waitFor(() => {
      expect(cancelTwo).toBeDisabled();
      expect(screen.getByRole('status')).toHaveTextContent('Cancelled "Request One".');
    });

    resolveSecond({ id: 'req-2', title: 'Request Two', status: 'queued' });
    await waitFor(() => expect(cancelTwo).toBeEnabled());

    fireEvent.click(screen.getByRole('tab', { name: /Active Queue/ }));
    expect(router.state.location.search).toBe('?tab=active');
  });

  it('polls every 3s only when active jobs exist and respects TanStack focusManager', async () => {
    vi.useFakeTimers();
    let active = true;
    const getQueue = vi.fn().mockImplementation(async () => [
      {
        id: 'job-1',
        title: 'Active Job',
        kind: 'download',
        status: active ? 'running' : 'completed',
      },
    ]);
    const api = createMockArrApi({
      getQueue,
      getRequests: vi.fn().mockResolvedValue([]),
    });

    focusManager.setFocused(true);

    renderWithProviders(<ArrQueueView searchPlaceholder="Query" grabLabel="Grab" />, {
      api,
      initialEntries: ['/queue'],
    });

    await act(async () => {
      await vi.advanceTimersByTimeAsync(10);
    });
    expect(getQueue).toHaveBeenCalledTimes(1);

    await act(async () => {
      await vi.advanceTimersByTimeAsync(3000);
    });
    expect(getQueue).toHaveBeenCalledTimes(2);

    act(() => {
      focusManager.setFocused(false);
    });
    await act(async () => {
      await vi.advanceTimersByTimeAsync(3000);
    });
    expect(getQueue).toHaveBeenCalledTimes(2);

    active = false;
    await act(async () => {
      focusManager.setFocused(true);
      await vi.advanceTimersByTimeAsync(10);
    });
    expect(getQueue).toHaveBeenCalledTimes(3);

    await act(async () => {
      await vi.advanceTimersByTimeAsync(9000);
    });
    expect(getQueue).toHaveBeenCalledTimes(3);
  });

  it('supports progressbar ARIA and sortable/filterable Prowlarr search with composite keys', async () => {
    const errorSpy = vi.spyOn(console, 'error').mockImplementation(() => {});
    const api = createMockArrApi({
      getQueue: vi.fn().mockResolvedValue([
        { id: 'job-1', title: 'Active Job', kind: 'download', status: 'running', progress: 42 },
        { id: 'job-2', title: 'Overflow Job', kind: 'download', status: 'running', progress: 150 },
      ]),
      getRequests: vi.fn().mockResolvedValue([]),
      searchReleases: vi.fn().mockResolvedValue([
        {
          id: 'dup-guid',
          indexerId: 1,
          title: 'Small Release',
          indexer: 'Indexer B',
          protocol: 'torrent',
          sizeBytes: 1024,
          seeders: 10,
        },
        {
          id: 'dup-guid',
          indexerId: 2,
          title: 'Large Release',
          indexer: 'Indexer A',
          protocol: 'usenet',
          sizeBytes: 8192,
          seeders: 2,
        },
      ]),
    });

    const { router } = renderWithProviders(
      <ArrQueueView searchPlaceholder="Query" grabLabel="Grab" />,
      { api, initialEntries: ['/queue?tab=active'] },
    );

    const activeBar = await screen.findByRole('progressbar', { name: 'Active Job progress' });
    expect(activeBar).toHaveAttribute('aria-valuenow', '42');
    expect(screen.getByRole('progressbar', { name: 'Overflow Job progress' })).toHaveAttribute(
      'aria-valuenow',
      '100',
    );

    fireEvent.click(screen.getByRole('tab', { name: 'Prowlarr Search' }));
    expect(router.state.location.search).toBe('?tab=search');

    fireEvent.change(screen.getByLabelText('Search releases'), { target: { value: 'test' } });
    fireEvent.click(screen.getByRole('button', { name: 'Search Releases' }));

    expect(await screen.findByText('Large Release')).toBeInTheDocument();
    expect(screen.getByText('Small Release')).toBeInTheDocument();

    const rowsDesc = screen.getAllByRole('row').slice(1);
    expect(rowsDesc[0]).toHaveTextContent('Large Release');

    fireEvent.click(screen.getByRole('button', { name: 'Size' }));
    const rowsAsc = screen.getAllByRole('row').slice(1);
    expect(rowsAsc[0]).toHaveTextContent('Small Release');

    fireEvent.change(screen.getByLabelText('Filter protocol'), { target: { value: 'usenet' } });
    expect(screen.getByText('Large Release')).toBeInTheDocument();
    expect(screen.queryByText('Small Release')).not.toBeInTheDocument();

    const keyWarnings = errorSpy.mock.calls.filter((call) =>
      call.some((arg) => typeof arg === 'string' && arg.includes('same key')),
    );
    expect(keyWarnings).toHaveLength(0);
  });

  it('displays raw request title when present and falls back to libraryExternalId or remoteRequestId', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(
      async () =>
        new Response(
          JSON.stringify({
            items: [
              {
                remoteRequestId: 'req-1',
                title: '  My Request Title  ',
                libraryExternalId: 'lib-1',
                status: 'running',
              },
              {
                remoteRequestId: 'req-2',
                title: '   ',
                libraryExternalId: 'lib-2',
                status: 'queued',
              },
              {
                remoteRequestId: 'req-3',
                status: 'completed',
              },
            ],
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        ),
    );

    const baseApi = createArrBaseApi();
    const mapped = await baseApi.getRequests();
    expect(mapped.map((item) => item.title)).toEqual(['My Request Title', 'lib-2', 'req-3']);

    renderWithProviders(<ArrQueueView searchPlaceholder="Query" grabLabel="Grab" />, {
      api: createMockArrApi({ getRequests: baseApi.getRequests }),
      initialEntries: ['/queue?tab=history'],
    });

    expect(await screen.findByText('My Request Title', { selector: 'p' })).toBeInTheDocument();
    expect(screen.getByText('lib-2', { selector: 'p' })).toBeInTheDocument();
    expect(screen.getByText('req-3', { selector: 'p' })).toBeInTheDocument();
  });
});

describe('ArrSettingsShell', () => {
  it('renders compact status table, omits redundant API Docs link, shows isDirty indicator, and disables Save when clean', () => {
    const onRefresh = vi.fn();
    const onSubmit = vi.fn((event: { preventDefault: () => void }) => event.preventDefault());

    const { rerender } = render(
      <ArrSettingsShell
        docsUrl="https://example.org/docs"
        integrations={[
          {
            id: 'prowlarr',
            name: 'Prowlarr',
            envVar: 'PROWLARR_URL',
            configured: true,
            enabled: true,
            endpoint: 'http://prowlarr:9696',
          },
          {
            id: 'sab',
            name: 'SABnzbd',
            envVar: 'SABNZBD_URL',
            configured: true,
            enabled: false,
            note: 'SABNZBD_API_KEY missing',
          },
        ]}
        paths={[
          {
            id: 'manga',
            label: 'Manga Library Directory',
            envVar: 'MANGA_DIR',
            path: '/data/media/manga',
          },
        ]}
        loading={false}
        saving={false}
        hasData
        isDirty={false}
        error={null}
        onRefresh={onRefresh}
        onSubmit={onSubmit}
        preferencesTitle="Preferences"
      >
        <label>
          <span>Auto-sync metadata</span>
          <input type="checkbox" defaultChecked />
        </label>
      </ArrSettingsShell>,
    );

    expect(screen.getByRole('button', { name: 'Save Settings' })).toBeDisabled();
    expect(screen.queryByRole('link', { name: /API Docs/i })).not.toBeInTheDocument();
    expect(screen.getByRole('table')).toBeInTheDocument();
    expect(screen.getByText('PROWLARR_URL')).toBeInTheDocument();
    expect(screen.getByText('SABNZBD_API_KEY missing')).toBeInTheDocument();
    expect(screen.getByText('MANGA_DIR')).toBeInTheDocument();
    expect(screen.getByLabelText('Auto-sync metadata')).toBeChecked();

    rerender(
      <ArrSettingsShell
        docsUrl="https://example.org/docs"
        integrations={[]}
        paths={[]}
        loading={false}
        saving={false}
        hasData
        isDirty
        error={null}
        notice="Settings saved."
        onRefresh={onRefresh}
        onSubmit={onSubmit}
        preferencesTitle="Preferences"
      >
        <div />
      </ArrSettingsShell>,
    );

    expect(screen.getByText('Unsaved changes')).toBeInTheDocument();
    expect(screen.getByRole('status')).toHaveTextContent('Settings saved.');
    expect(screen.getByRole('button', { name: 'Save Settings' })).toBeEnabled();

    fireEvent.click(screen.getByRole('button', { name: 'Refresh' }));
    expect(onRefresh).toHaveBeenCalledTimes(1);

    fireEvent.click(screen.getByRole('button', { name: 'Save Settings' }));
    expect(onSubmit).toHaveBeenCalledTimes(1);
  });
});

describe('Slice 1C primitives and modals', () => {
  it('exports formatActionError and useDebouncedState from primitives and keeps runWithConcurrency root-only', () => {
    expect(typeof primitives.formatActionError).toBe('function');
    expect(typeof primitives.useDebouncedState).toBe('function');
    expect('runWithConcurrency' in primitives).toBe(false);
    expect(typeof runWithConcurrency).toBe('function');
  });

  it('useDebouncedState syncs externalValue on first render, cancels pending timer, and supports setImmediateValue', () => {
    vi.useFakeTimers();
    const observedRenders: Array<{ external: string; value: string; debouncedValue: string }> = [];
    let latestController!: ReturnType<typeof useDebouncedState<string>>;

    function Harness({ external }: { external: string }) {
      const controller = useDebouncedState(external, 200);
      latestController = controller;
      observedRenders.push({
        external,
        value: controller.value,
        debouncedValue: controller.debouncedValue,
      });
      return (
        <div>
          <span data-testid="value">{controller.value}</span>
          <span data-testid="debounced">{controller.debouncedValue}</span>
        </div>
      );
    }

    const { rerender } = render(<Harness external="alpha" />);
    expect(screen.getByTestId('value')).toHaveTextContent('alpha');
    expect(screen.getByTestId('debounced')).toHaveTextContent('alpha');

    // Typing schedules debounce; clear-then-retype leaves only final value.
    act(() => {
      latestController.setValue('temp');
    });
    expect(screen.getByTestId('value')).toHaveTextContent('temp');
    expect(screen.getByTestId('debounced')).toHaveTextContent('alpha');

    act(() => {
      latestController.setValue('');
      latestController.setValue('beta');
    });
    act(() => {
      vi.advanceTimersByTime(200);
    });
    expect(screen.getByTestId('value')).toHaveTextContent('beta');
    expect(screen.getByTestId('debounced')).toHaveTextContent('beta');

    // setImmediateValue updates both synchronously and cancels pending timer.
    act(() => {
      latestController.setValue('pending-stale');
    });
    act(() => {
      latestController.setImmediateValue('immediate');
    });
    expect(screen.getByTestId('value')).toHaveTextContent('immediate');
    expect(screen.getByTestId('debounced')).toHaveTextContent('immediate');
    act(() => {
      vi.advanceTimersByTime(250);
    });
    expect(screen.getByTestId('debounced')).toHaveTextContent('immediate');

    // Changing externalValue updates BOTH value and debouncedValue on the first render with zero stale frame and cancels pending timer.
    act(() => {
      latestController.setValue('will-cancel');
    });
    observedRenders.length = 0;
    rerender(<Harness external="gamma" />);
    expect(observedRenders.length).toBeGreaterThan(0);
    expect(observedRenders[0]).toEqual({
      external: 'gamma',
      value: 'gamma',
      debouncedValue: 'gamma',
    });
    expect(screen.getByTestId('value')).toHaveTextContent('gamma');
    expect(screen.getByTestId('debounced')).toHaveTextContent('gamma');
    act(() => {
      vi.advanceTimersByTime(250);
    });
    expect(screen.getByTestId('value')).toHaveTextContent('gamma');
    expect(screen.getByTestId('debounced')).toHaveTextContent('gamma');
  });

  it('useDebouncedState respects isEquivalent when externalValue commits a trimmed match', () => {
    vi.useFakeTimers();
    let latestController!: ReturnType<typeof useDebouncedState<string>>;
    const isTrimmedEqual = (local: string, external: string) => local.trim() === external.trim();

    function Harness({ external }: { external: string }) {
      const controller = useDebouncedState(external, 200, { isEquivalent: isTrimmedEqual });
      latestController = controller;
      return (
        <div>
          <span data-testid="value">{controller.value}</span>
          <span data-testid="debounced">{controller.debouncedValue}</span>
        </div>
      );
    }

    const { rerender } = render(<Harness external="" />);

    act(() => {
      latestController.setValue('Star ');
    });
    act(() => {
      vi.advanceTimersByTime(200);
    });
    expect(screen.getByTestId('value').textContent).toBe('Star ');
    expect(screen.getByTestId('debounced').textContent).toBe('Star ');

    // User continues typing while URL commits trimmed "Star".
    act(() => {
      latestController.setValue('Star W');
    });
    rerender(<Harness external="Star" />);

    expect(screen.getByTestId('value').textContent).toBe('Star W');
    expect(screen.getByTestId('debounced').textContent).toBe('Star ');

    act(() => {
      vi.advanceTimersByTime(200);
    });
    expect(screen.getByTestId('value').textContent).toBe('Star W');
    expect(screen.getByTestId('debounced').textContent).toBe('Star W');

    // A non-equivalent external jump syncs both synchronously and cancels pending timers.
    act(() => {
      latestController.setValue('Pending Cancel');
    });
    rerender(<Harness external="Other" />);
    expect(screen.getByTestId('value').textContent).toBe('Other');
    expect(screen.getByTestId('debounced').textContent).toBe('Other');

    act(() => {
      vi.advanceTimersByTime(250);
    });
    expect(screen.getByTestId('value').textContent).toBe('Other');
    expect(screen.getByTestId('debounced').textContent).toBe('Other');
  });

  it('runWithConcurrency caps active workers, preserves order, settles rejections, and handles empty arrays', async () => {
    await expect(runWithConcurrency([], 4, async () => 'x')).resolves.toEqual([]);

    let active = 0;
    let maxActive = 0;
    const resolvers: Array<() => void> = [];
    const items = [0, 1, 2, 3, 4, 5, 6, 7];

    const promise = runWithConcurrency(items, 4, (item) => {
      active += 1;
      maxActive = Math.max(maxActive, active);
      return new Promise<string>((resolve, reject) => {
        resolvers[item] = () => {
          active -= 1;
          if (item === 2) {
            reject(new Error('boom-2'));
          } else {
            resolve(`ok-${item}`);
          }
        };
      });
    });

    await Promise.resolve();
    expect(maxActive).toBe(4);
    expect(active).toBe(4);

    // Resolve out of order to confirm input ordering is preserved.
    resolvers[3]();
    await Promise.resolve();
    await Promise.resolve();
    resolvers[0]();
    resolvers[2]();
    resolvers[1]();
    await Promise.resolve();
    await Promise.resolve();
    for (let i = 4; i < items.length; i += 1) {
      await waitFor(() => expect(resolvers[i]).toBeDefined());
      resolvers[i]();
    }

    const results = await promise;
    expect(maxActive).toBe(4);
    expect(results).toHaveLength(8);
    expect(results[0]).toEqual({ status: 'fulfilled', value: 'ok-0' });
    expect(results[2].status).toBe('rejected');
    expect((results[2] as PromiseRejectedResult).reason).toBeInstanceOf(Error);
    expect(results[7]).toEqual({ status: 'fulfilled', value: 'ok-7' });
  });

  it('ImageLightbox clamps active index cleanly when images shrink', () => {
    const onClose = vi.fn();
    const { rerender } = render(
      <ImageLightbox
        images={[
          { src: '/1.png', alt: 'First' },
          { src: '/2.png', alt: 'Second' },
          { src: '/3.png', alt: 'Third' },
        ]}
        initialIndex={0}
        onClose={onClose}
      />,
    );

    fireEvent.keyDown(window, { key: 'ArrowRight' });
    fireEvent.keyDown(window, { key: 'ArrowRight' });
    expect(screen.getByRole('img', { name: 'Third' })).toBeInTheDocument();
    expect(screen.getByText('3 / 3')).toBeInTheDocument();

    rerender(
      <ImageLightbox
        images={[
          { src: '/1.png', alt: 'First' },
          { src: '/2.png', alt: 'Second' },
        ]}
        initialIndex={0}
        onClose={onClose}
      />,
    );

    expect(screen.getByRole('dialog')).toBeInTheDocument();
    expect(screen.getByRole('img', { name: 'Second' })).toBeInTheDocument();
    expect(screen.getByText('2 / 2')).toBeInTheDocument();
  });

  it('Toast always mounts separate polite and assertive live regions and clears evicted timers past cap of 5', () => {
    vi.useFakeTimers();
    const clearTimeoutSpy = vi.spyOn(window, 'clearTimeout');
    let toastApi!: ReturnType<typeof useToast>;

    function Harness() {
      toastApi = useToast();
      return <div>Content</div>;
    }

    const { container } = render(
      <ToastProvider defaultDurationMs={5000}>
        <Harness />
      </ToastProvider>,
    );

    const politeRegion = container.querySelector('[aria-live="polite"]');
    const assertiveRegion = container.querySelector('[aria-live="assertive"]');
    expect(politeRegion).not.toBeNull();
    expect(assertiveRegion).not.toBeNull();

    act(() => {
      toastApi.info('Toast 1');
      toastApi.info('Toast 2');
      toastApi.info('Toast 3');
      toastApi.info('Toast 4');
      toastApi.error('Error 5');
    });

    expect(politeRegion?.querySelector('[role="alert"]')).toBeNull();
    expect(assertiveRegion?.querySelector('[role="alert"]')).toHaveTextContent('Error 5');

    const clearsBeforeEviction = clearTimeoutSpy.mock.calls.length;
    act(() => {
      toastApi.info('Toast 6');
    });

    expect(clearTimeoutSpy.mock.calls.length).toBeGreaterThan(clearsBeforeEviction);
    expect(screen.queryByText('Toast 1')).not.toBeInTheDocument();
    expect(screen.getByText('Toast 6')).toBeInTheDocument();
  });

  it('SearchableSelect closes on Tab and external blur, stays open on null relatedTarget, and clamps activeIndex when options shrink', () => {
    const onChange = vi.fn();
    const { rerender } = render(
      <div>
        <button type="button">Outside</button>
        <SearchableSelect
          ariaLabel="Source"
          value="opt-4"
          onChange={onChange}
          options={[
            { value: 'opt-1', label: 'One' },
            { value: 'opt-2', label: 'Two' },
            { value: 'opt-3', label: 'Three' },
            { value: 'opt-4', label: 'Four' },
          ]}
        />
      </div>,
    );

    const trigger = screen.getByRole('button', { name: 'Source' });
    fireEvent.click(trigger);
    const combobox = screen.getByRole('combobox', { name: 'Search Source' });
    expect(combobox).toHaveAttribute('aria-activedescendant', expect.stringContaining('-opt-3'));

    // Shrinking options resets/clamps activeIndex instead of pointing past the end.
    rerender(
      <div>
        <button type="button">Outside</button>
        <SearchableSelect
          ariaLabel="Source"
          value="opt-4"
          onChange={onChange}
          options={[
            { value: 'opt-1', label: 'One' },
            { value: 'opt-2', label: 'Two' },
          ]}
        />
      </div>,
    );
    expect(combobox).toHaveAttribute('aria-activedescendant', expect.stringContaining('-opt-0'));

    // Blur with relatedTarget: null keeps dropdown open.
    fireEvent.blur(combobox, { relatedTarget: null });
    expect(screen.getByRole('listbox', { name: 'Source' })).toBeInTheDocument();

    // Blur with external relatedTarget closes dropdown.
    const outsideButton = screen.getByRole('button', { name: 'Outside' });
    fireEvent.blur(combobox, { relatedTarget: outsideButton });
    expect(screen.queryByRole('listbox', { name: 'Source' })).not.toBeInTheDocument();

    // Tab closes dropdown without calling preventDefault.
    fireEvent.click(trigger);
    const reopenedCombobox = screen.getByRole('combobox', { name: 'Search Source' });
    const tabEvent = new KeyboardEvent('keydown', { key: 'Tab', bubbles: true, cancelable: true });
    act(() => {
      reopenedCombobox.dispatchEvent(tabEvent);
    });
    expect(tabEvent.defaultPrevented).toBe(false);
    expect(screen.queryByRole('listbox', { name: 'Source' })).not.toBeInTheDocument();
  });

  it('locks ExtensionTrustModal and BrowseDetailModal dismissal while busy/requesting', () => {
    const onCloseTrust = vi.fn();
    const { unmount } = render(
      <ExtensionTrustModal
        bundle={{
          id: 'ext-lock',
          repoId: 'repo-1',
          name: 'Locked Bundle',
          version: '1.0.0',
          sha256: 'a'.repeat(32),
          trustStatus: 'pending_approval',
          bundleUrl: 'https://example.org/lock.px',
          installed: true,
          enabled: false,
          capabilities: [],
        }}
        trustGateName="TrustGate"
        statusLabel="Pending"
        hasEcosystems={false}
        busy
        onApprove={vi.fn()}
        onDisable={vi.fn()}
        onClose={onCloseTrust}
      />,
    );

    expect(screen.getByRole('button', { name: 'Close modal' })).toBeDisabled();
    fireEvent.keyDown(window, { key: 'Escape' });
    expect(onCloseTrust).not.toHaveBeenCalled();
    unmount();

    const onCloseDetail = vi.fn();
    const { rerender } = render(
      <BrowseDetailModal
        selectedItem={{
          providerId: 'ext-1',
          externalId: 'item-1',
          title: 'Detail Item',
          contentRating: 'safe',
        }}
        detail={{
          providerId: 'ext-1',
          externalId: 'item-1',
          title: 'Detail Item',
          contentRating: 'safe',
        }}
        coverUrl={null}
        loadingDetail={false}
        detailError={null}
        requesting
        isMetadataOnly={false}
        onClose={onCloseDetail}
        onDownload={vi.fn()}
      />,
    );

    expect(screen.getByRole('button', { name: 'Close modal' })).toBeDisabled();
    expect(screen.getByRole('button', { name: 'Close' })).toBeDisabled();
    fireEvent.keyDown(window, { key: 'Escape' });
    expect(onCloseDetail).not.toHaveBeenCalled();

    rerender(
      <BrowseDetailModal
        selectedItem={{
          providerId: 'ext-1',
          externalId: 'item-1',
          title: 'Detail Item',
          contentRating: 'safe',
        }}
        detail={null}
        coverUrl={null}
        loadingDetail={false}
        detailError="Failed"
        requesting
        isMetadataOnly={false}
        onClose={onCloseDetail}
        onDownload={vi.fn()}
      />,
    );

    expect(screen.getByRole('button', { name: 'Close modal' })).toBeDisabled();
    expect(screen.getByRole('button', { name: 'Close' })).toBeDisabled();
  });
});
