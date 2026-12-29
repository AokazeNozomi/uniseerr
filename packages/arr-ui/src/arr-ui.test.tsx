import { act, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { BookOpen } from 'lucide-react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { createArrBaseApi } from './api';
import { ArrAppShell } from './AppShell';
import { ArrSettingsShell } from './ArrSettingsShell';
import { ArrAuthView } from './AuthView';
import { ArrBrowseView } from './BrowseView';
import { ExtensionSettingsModal } from './ExtensionSettingsModal';
import { ApiError, isSafeHttpOrRelativeUrl, requestJson } from './http';
import { Layout } from './Layout';
import { ArrQueueView } from './QueueView';
import { ToastProvider } from './Toast';
import { Modal } from './ui';

beforeEach(() => {
  window.history.replaceState(null, '', '/');
  window.localStorage.clear();
});

afterEach(() => {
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
  it('sets aria-current="page", drops Beta badge, widens container, and displays nav counts', () => {
    const onSelectTab = vi.fn();
    render(
      <Layout
        appName="Phonarr"
        AppIcon={BookOpen}
        accent="amber"
        activeTab="queue"
        queueCount={4}
        reviewCount={1}
        onSelectTab={onSelectTab}
        username="admin"
        onLogout={vi.fn()}
      >
        <div>Body</div>
      </Layout>,
    );

    expect(screen.queryByText('Beta')).not.toBeInTheDocument();
    expect(screen.getByRole('main')).toHaveClass('max-w-[1600px]');
    const queueButtons = screen.getAllByRole('button', { name: /Queue/ });
    for (const button of queueButtons) {
      expect(button).toHaveAttribute('aria-current', 'page');
      expect(button).toHaveTextContent('4');
    }
    const extensionsButton = screen.getAllByRole('button', { name: /Extensions/ })[0];
    expect(extensionsButton).toHaveTextContent('1');
    const settingsButton = screen.getAllByRole('button', { name: 'Settings' })[0];
    expect(settingsButton).not.toHaveAttribute('aria-current');
    fireEvent.click(settingsButton);
    expect(onSelectTab).toHaveBeenCalledWith('settings');
  });
});

describe('requestJson', () => {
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
  it('shows empty state with Open Extensions button when no providers are enabled', async () => {
    const onOpenExtensions = vi.fn();
    vi.spyOn(globalThis, 'fetch').mockResolvedValue(
      new Response(JSON.stringify({ providers: [] }), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      }),
    );

    render(
      <ToastProvider>
        <ArrBrowseView appName="Phonarr" username="alice" onOpenExtensions={onOpenExtensions} />
      </ToastProvider>,
    );

    expect(await screen.findByText('No enabled extensions')).toBeInTheDocument();
    fireEvent.click(screen.getByRole('button', { name: 'Open Extensions' }));
    expect(onOpenExtensions).toHaveBeenCalledTimes(1);
  });

  it('defaults to first non-metadata extension, syncs ?provider=, groups dropdown, switches Popular/Latest & Table/Grid, applies aspect, shows In Library/Queued, supports 1-click + Queue, and hides raw externalId', async () => {
    window.history.replaceState(null, '', '/browse');
    const capturedBodies: unknown[] = [];
    const requestedUrls: string[] = [];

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
        capturedBodies.push(JSON.parse(String(init.body)));
        return new Response(JSON.stringify({ remoteRequestId: 'req-fresh' }), {
          status: 202,
          headers: { 'Content-Type': 'application/json' },
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    render(
      <ToastProvider>
        <ArrBrowseView
          appName="Inkarr"
          username="alice"
          aspect="portrait"
          libraryKeys={new Set(['source-a:RAW-ID-1'])}
          queuedKeys={new Set(['source-a:RAW-ID-2'])}
          onOpenExtensions={vi.fn()}
        />
      </ToastProvider>,
    );

    expect(await screen.findByText('Fresh Item')).toBeInTheDocument();
    expect(window.location.search).toBe('?provider=source-a');
    expect(screen.getByText('In Library', { selector: 'span' })).toBeInTheDocument();
    expect(screen.getByText('Queued', { selector: 'span' })).toBeInTheDocument();

    // Raw externalId must not appear on Browse cards.
    expect(screen.queryByText('RAW-ID-1')).not.toBeInTheDocument();
    expect(screen.queryByText('RAW-ID-3')).not.toBeInTheDocument();

    // Portrait aspect applied to cover wrapper.
    const coverImg = screen.getByRole('img', { name: 'Fresh Item' });
    expect(coverImg.parentElement).toHaveClass('aspect-[2/3]');

    // Extension picker groups Downloadable above Metadata Only.
    fireEvent.click(screen.getByRole('button', { name: 'Provider' }));
    const listbox = screen.getByRole('listbox', { name: 'Provider' });
    const headers = within(listbox)
      .getAllByRole('presentation')
      .map((el) => el.textContent);
    expect(headers).toEqual(['Downloadable', 'Metadata Only']);
    fireEvent.keyDown(screen.getByRole('combobox', { name: 'Search Provider' }), {
      key: 'Escape',
    });

    // Popular -> Latest sends sort=latest.
    fireEvent.click(screen.getByRole('button', { name: 'Latest' }));
    await waitFor(() =>
      expect(requestedUrls.some((url) => url.includes('sort=latest'))).toBe(true),
    );

    // 1-click + Queue on Fresh Item shows toast feedback.
    fireEvent.click(screen.getByRole('button', { name: 'Queue Fresh Item' }));
    await waitFor(() =>
      expect(capturedBodies[0]).toMatchObject({
        providerId: 'source-a',
        externalId: 'RAW-ID-3',
        title: 'Fresh Item',
        options: { isAdult: true },
      }),
    );
    expect(await screen.findByRole('status')).toHaveTextContent('Queued "Fresh Item".');

    // Toggle to table view and verify raw ID still hidden.
    fireEvent.click(screen.getByRole('button', { name: 'Table view' }));
    expect(screen.getByRole('table')).toBeInTheDocument();
    expect(screen.queryByText('RAW-ID-3')).not.toBeInTheDocument();
  });

  it('keeps Previous button visible on empty page 2, supports landscape aspect, and disables Next when hasMore is false', async () => {
    window.history.replaceState(null, '', '/browse');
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

    render(
      <ToastProvider>
        <ArrBrowseView appName="Phonarr" aspect="landscape" onOpenExtensions={vi.fn()} />
      </ToastProvider>,
    );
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
    window.history.replaceState(null, '', '/browse');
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

    render(
      <ToastProvider>
        <ArrBrowseView appName="Inkarr" onOpenExtensions={vi.fn()} />
      </ToastProvider>,
    );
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

  it('renders detail load and download errors inside the modal and forwards tags', async () => {
    window.history.replaceState(null, '', '/browse');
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
                contentRating: 'safe',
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
            contentRating: 'safe',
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

    render(
      <ToastProvider>
        <ArrBrowseView appName="Inkarr" username="bob" onOpenExtensions={vi.fn()} />
      </ToastProvider>,
    );
    fireEvent.click(await screen.findByText('Sample Work'));

    const firstDialog = screen.getByRole('dialog');
    expect(await within(firstDialog).findByRole('alert')).toHaveTextContent('Upstream unavailable');
    fireEvent.click(within(firstDialog).getByRole('button', { name: 'Close' }));

    failDetail = false;
    fireEvent.click(screen.getByText('Sample Work'));
    const secondDialog = screen.getByRole('dialog');
    fireEvent.click(await within(secondDialog).findByRole('button', { name: 'Download' }));

    expect(await within(secondDialog).findByRole('alert')).toHaveTextContent('Queue is full');
    expect(capturedBody).toEqual({
      providerId: 'ext-1',
      externalId: 'W-1',
      title: 'Sample Work',
      requestedBy: 'bob',
      translate: false,
      creators: ['Author A'],
      tags: ['slice-of-life'],
      options: { isAdult: false },
    });
  });

  it('sends translate: false by default and translate: true when Needs translation (KeigoSub) is checked', async () => {
    window.history.replaceState(null, '', '/browse');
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

    render(
      <ToastProvider>
        <ArrBrowseView appName="Inkarr" username="alice" onOpenExtensions={vi.fn()} />
      </ToastProvider>,
    );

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
    window.history.replaceState(null, '', '/browse');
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

    const { rerender } = render(
      <ToastProvider>
        <ArrBrowseView appName="Inkarr" username="alice" onOpenExtensions={vi.fn()} />
      </ToastProvider>,
    );

    expect(await screen.findByText('Work ext-1')).toBeInTheDocument();
    const translateCheckbox = screen.getByLabelText('Needs translation (KeigoSub)');

    // 1. Provider dropdown switch resets checkbox.
    fireEvent.click(translateCheckbox);
    expect(translateCheckbox).toBeChecked();
    fireEvent.click(screen.getByRole('button', { name: 'Provider' }));
    fireEvent.click(screen.getByRole('option', { name: 'Source Two' }));
    expect(await screen.findByText('Work ext-2')).toBeInTheDocument();
    expect(translateCheckbox).not.toBeChecked();

    // 2. External ?provider= URL change resets checkbox.
    fireEvent.click(translateCheckbox);
    expect(translateCheckbox).toBeChecked();
    act(() => {
      window.history.pushState(null, '', '/browse?provider=ext-1');
      window.dispatchEvent(new PopStateEvent('popstate'));
    });
    rerender(
      <ToastProvider>
        <ArrBrowseView appName="Inkarr" username="alice" onOpenExtensions={vi.fn()} />
      </ToastProvider>,
    );
    expect(await screen.findByText('Work ext-1')).toBeInTheDocument();
    expect(translateCheckbox).not.toBeChecked();

    // 3. Closing detail modal resets checkbox.
    fireEvent.click(translateCheckbox);
    expect(translateCheckbox).toBeChecked();
    fireEvent.click(screen.getByText('Work ext-1'));
    const firstDialog = screen.getByRole('dialog');
    fireEvent.click(await within(firstDialog).findByRole('button', { name: 'Close' }));
    expect(translateCheckbox).not.toBeChecked();

    // 4. Modal Download sends translate: true and resets checkbox.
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
    window.history.replaceState(null, '', '/browse');
    let resolveFirstRequest!: (response: Response) => void;
    let rejectSecondRequest!: (error: Error) => void;
    let postCount = 0;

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
            resolveFirstRequest = resolve;
          });
        }
        return new Promise<Response>((_resolve, reject) => {
          rejectSecondRequest = reject;
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    render(
      <ToastProvider>
        <ArrBrowseView appName="Phonarr" username="alice" onOpenExtensions={vi.fn()} />
      </ToastProvider>,
    );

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
    expect(within(reopenedDialogA).getByRole('button', { name: 'Queued' })).toBeDisabled();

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
      window.history.replaceState(null, '', '/browse');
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

      render(
        <ToastProvider>
          <ArrBrowseView appName="Inkarr" username="alice" onOpenExtensions={vi.fn()} />
        </ToastProvider>,
      );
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

  it('resets draft state when extensionName or settings props change', () => {
    const { rerender } = render(
      <ExtensionSettingsModal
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

describe('ArrAppShell', () => {
  it('hides the Browse tab when renderBrowse is omitted', async () => {
    render(
      <ArrAppShell
        appName="Inkarr"
        libraryNoun="manga"
        AppIcon={BookOpen}
        getAuthStatus={vi.fn().mockResolvedValue({
          initialized: true,
          authenticated: true,
          username: 'admin',
        })}
        setup={vi.fn()}
        login={vi.fn()}
        logout={vi.fn()}
        renderLibrary={() => <div>Library Content</div>}
        renderQueue={() => <div>Queue Content</div>}
        renderExtensions={() => <div>Extensions Content</div>}
        renderSettings={() => <div>Settings Content</div>}
      />,
    );

    expect(await screen.findByText('Library Content')).toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Browse' })).not.toBeInTheDocument();
  });
});

describe('ArrQueueView', () => {
  it('tracks concurrent cancel actions independently, hides Cancel on terminal rows, and syncs tabs via URL', async () => {
    window.history.replaceState(null, '', '/queue?tab=history');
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

    render(
      <ToastProvider>
        <ArrQueueView
          username="admin"
          searchPlaceholder="Query"
          grabLabel="Grab"
          getQueue={vi.fn().mockResolvedValue([])}
          getRequests={vi.fn().mockResolvedValue([
            { id: 'req-1', title: 'Request One', status: 'queued' },
            { id: 'req-2', title: 'Request Two', status: 'downloading' },
            { id: 'req-3', title: 'Done Request', status: 'completed' },
            { id: 'req-4', title: 'Failed Request', status: 'failed' },
          ])}
          cancelRequest={cancelRequest}
          searchReleases={vi.fn()}
          createRequest={vi.fn()}
        />
      </ToastProvider>,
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

    resolveFirst({ id: 'req-1', title: 'Request One', status: 'cancelled' });
    await waitFor(() => {
      expect(cancelTwo).toBeDisabled();
      expect(screen.getByRole('status')).toHaveTextContent('Cancelled "Request One".');
    });

    resolveSecond({ id: 'req-2', title: 'Request Two', status: 'queued' });
    await waitFor(() => expect(cancelTwo).toBeEnabled());

    // Switching tabs updates URL query param.
    fireEvent.click(screen.getByRole('tab', { name: /Active Queue/ }));
    expect(window.location.search).toBe('?tab=active');
  });

  it('polls every 3s only when active jobs exist and respects document visibility', async () => {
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
    const getRequests = vi.fn().mockResolvedValue([]);

    Object.defineProperty(document, 'visibilityState', {
      configurable: true,
      get: () => 'visible',
    });

    render(
      <ToastProvider>
        <ArrQueueView
          username="admin"
          searchPlaceholder="Query"
          grabLabel="Grab"
          getQueue={getQueue}
          getRequests={getRequests}
          cancelRequest={vi.fn()}
          searchReleases={vi.fn()}
          createRequest={vi.fn()}
        />
      </ToastProvider>,
    );

    await act(async () => {
      await Promise.resolve();
    });
    expect(getQueue).toHaveBeenCalledTimes(1);

    await act(async () => {
      await vi.advanceTimersByTimeAsync(3000);
    });
    expect(getQueue).toHaveBeenCalledTimes(2);

    // Hidden tab skips polling.
    Object.defineProperty(document, 'visibilityState', {
      configurable: true,
      get: () => 'hidden',
    });
    await act(async () => {
      await vi.advanceTimersByTimeAsync(3000);
    });
    expect(getQueue).toHaveBeenCalledTimes(2);

    // Returning visible refreshes once and transitions to terminal, stopping interval.
    active = false;
    Object.defineProperty(document, 'visibilityState', {
      configurable: true,
      get: () => 'visible',
    });
    await act(async () => {
      document.dispatchEvent(new Event('visibilitychange'));
      await Promise.resolve();
    });
    expect(getQueue).toHaveBeenCalledTimes(3);

    await act(async () => {
      await vi.advanceTimersByTimeAsync(9000);
    });
    expect(getQueue).toHaveBeenCalledTimes(3);
  });

  it('supports progressbar ARIA and sortable/filterable Prowlarr search with composite keys', async () => {
    window.history.replaceState(null, '', '/queue?tab=active');
    const errorSpy = vi.spyOn(console, 'error').mockImplementation(() => {});
    const searchReleases = vi.fn().mockResolvedValue([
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
    ]);

    render(
      <ToastProvider>
        <ArrQueueView
          username="admin"
          searchPlaceholder="Query"
          grabLabel="Grab"
          getQueue={vi.fn().mockResolvedValue([
            { id: 'job-1', title: 'Active Job', kind: 'download', status: 'running', progress: 42 },
            { id: 'job-2', title: 'Overflow Job', kind: 'download', status: 'running', progress: 150 },
          ])}
          getRequests={vi.fn().mockResolvedValue([])}
          cancelRequest={vi.fn()}
          searchReleases={searchReleases}
          createRequest={vi.fn()}
        />
      </ToastProvider>,
    );

    const activeBar = await screen.findByRole('progressbar', { name: 'Active Job progress' });
    expect(activeBar).toHaveAttribute('aria-valuenow', '42');
    expect(screen.getByRole('progressbar', { name: 'Overflow Job progress' })).toHaveAttribute(
      'aria-valuenow',
      '100',
    );

    fireEvent.click(screen.getByRole('tab', { name: 'Prowlarr Search' }));
    expect(window.location.search).toBe('?tab=search');

    fireEvent.change(screen.getByLabelText('Search releases'), { target: { value: 'test' } });
    fireEvent.click(screen.getByRole('button', { name: 'Search Releases' }));

    expect(await screen.findByText('Large Release')).toBeInTheDocument();
    expect(screen.getByText('Small Release')).toBeInTheDocument();

    // Default sort by sizeBytes descending puts Large Release first.
    const rowsDesc = screen.getAllByRole('row').slice(1);
    expect(rowsDesc[0]).toHaveTextContent('Large Release');

    // Clicking Size toggles ascending.
    fireEvent.click(screen.getByRole('button', { name: 'Size' }));
    const rowsAsc = screen.getAllByRole('row').slice(1);
    expect(rowsAsc[0]).toHaveTextContent('Small Release');

    // Protocol filter narrows results.
    fireEvent.change(screen.getByLabelText('Filter protocol'), { target: { value: 'usenet' } });
    expect(screen.getByText('Large Release')).toBeInTheDocument();
    expect(screen.queryByText('Small Release')).not.toBeInTheDocument();

    const keyWarnings = errorSpy.mock.calls.filter((call) =>
      call.some((arg) => typeof arg === 'string' && arg.includes('same key')),
    );
    expect(keyWarnings).toHaveLength(0);
  });

  it('displays raw request title when present and falls back to libraryExternalId or remoteRequestId', async () => {
    window.history.replaceState(null, '', '/queue?tab=history');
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

    const api = createArrBaseApi();
    const mapped = await api.getRequests();
    expect(mapped.map((item) => item.title)).toEqual(['My Request Title', 'lib-2', 'req-3']);

    render(
      <ToastProvider>
        <ArrQueueView
          username="admin"
          searchPlaceholder="Query"
          grabLabel="Grab"
          getQueue={vi.fn().mockResolvedValue([])}
          getRequests={api.getRequests}
          cancelRequest={vi.fn()}
          searchReleases={vi.fn()}
          createRequest={vi.fn()}
        />
      </ToastProvider>,
    );

    expect(await screen.findByText('My Request Title', { selector: 'p' })).toBeInTheDocument();
    expect(screen.getByText('lib-2', { selector: 'p' })).toBeInTheDocument();
    expect(screen.getByText('req-3', { selector: 'p' })).toBeInTheDocument();
  });
});

describe('ArrSettingsShell', () => {
  it('renders compact status table, omits subtitle and redundant API Docs link, and shows isDirty indicator', () => {
    const onRefresh = vi.fn();
    const onSubmit = vi.fn((event: { preventDefault: () => void }) => event.preventDefault());

    render(
      <ArrSettingsShell
        description="Should not be rendered."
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
        isDirty
        error={null}
        notice="Settings saved."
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

    expect(screen.queryByText('Should not be rendered.')).not.toBeInTheDocument();
    expect(screen.queryByRole('link', { name: /API Docs/i })).not.toBeInTheDocument();
    expect(screen.getByRole('table')).toBeInTheDocument();
    expect(screen.getByText('Unsaved changes')).toBeInTheDocument();
    expect(screen.getByRole('status')).toHaveTextContent('Settings saved.');
    expect(screen.getByText('PROWLARR_URL')).toBeInTheDocument();
    expect(screen.getByText('SABNZBD_API_KEY missing')).toBeInTheDocument();
    expect(screen.getByText('MANGA_DIR')).toBeInTheDocument();
    expect(screen.getByLabelText('Auto-sync metadata')).toBeChecked();

    fireEvent.click(screen.getByRole('button', { name: 'Refresh' }));
    expect(onRefresh).toHaveBeenCalledTimes(1);

    fireEvent.click(screen.getByRole('button', { name: 'Save Settings' }));
    expect(onSubmit).toHaveBeenCalledTimes(1);
  });
});
