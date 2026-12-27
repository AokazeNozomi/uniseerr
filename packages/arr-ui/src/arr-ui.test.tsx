import { fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { BookOpen } from 'lucide-react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ArrAppShell } from './AppShell';
import { ArrAuthView } from './AuthView';
import { ArrBrowseView } from './BrowseView';
import { ExtensionSettingsModal } from './ExtensionSettingsModal';
import { ApiError, requestJson } from './http';
import { Layout } from './Layout';
import { ArrQueueView } from './QueueView';
import { Modal } from './ui';

afterEach(() => {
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

    // Dragging from inside the modal out onto the backdrop must not close it.
    fireEvent.mouseDown(screen.getByRole('button', { name: 'Inside' }));
    fireEvent.mouseUp(dialog);
    expect(onClose).not.toHaveBeenCalled();

    // Clicking directly on the backdrop closes it.
    fireEvent.mouseDown(dialog);
    fireEvent.mouseUp(dialog);
    expect(onClose).toHaveBeenCalledTimes(1);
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
  it('sets aria-current="page" on active tab and calls onSelectTab', () => {
    const onSelectTab = vi.fn();
    render(
      <Layout
        appName="Phonarr"
        AppIcon={BookOpen}
        activeTab="queue"
        onSelectTab={onSelectTab}
        username="admin"
        onLogout={vi.fn()}
      >
        <div>Body</div>
      </Layout>,
    );

    const queueButtons = screen.getAllByRole('button', { name: 'Queue & Requests' });
    for (const button of queueButtons) {
      expect(button).toHaveAttribute('aria-current', 'page');
    }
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

    await expect(requestJson('/api/v1/extensions/test/approve', { method: 'POST' })).rejects.toMatchObject({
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
      <ArrBrowseView
        appName="Phonarr"
        username="alice"
        onOpenExtensions={onOpenExtensions}
      />,
    );

    expect(await screen.findByText('No enabled extensions')).toBeInTheDocument();
    fireEvent.click(screen.getByRole('button', { name: 'Open Extensions' }));
    expect(onOpenExtensions).toHaveBeenCalledTimes(1);
  });

  it('browses, searches, opens detail modal, and queues Download requests', async () => {
    let capturedRequestBody: unknown = null;
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/system/status') {
        return new Response(
          JSON.stringify({
            providers: [
              { id: 'sample-ext', name: 'Sample Store', enabled: true, ecosystem: 'phonarr-px' },
            ],
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }
      if (url.startsWith('/api/v1/catalog/browse?providerId=sample-ext&page=1')) {
        return new Response(
          JSON.stringify({
            items: [
              {
                providerId: 'sample-ext',
                externalId: 'ITEM-1',
                title: 'First Item',
                contentRating: 'safe',
                coverRef: 'opaque-token-1',
              },
            ],
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }
      if (url.startsWith('/api/v1/catalog/search?providerId=sample-ext&page=1&query=rain')) {
        return new Response(
          JSON.stringify({
            items: [
              {
                providerId: 'sample-ext',
                externalId: 'ITEM-2',
                title: 'Rain Track',
                contentRating: 'adult',
                creators: ['Circle Rain'],
              },
            ],
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }
      if (url === '/api/v1/catalog/sample-ext/ITEM-2') {
        return new Response(
          JSON.stringify({
            providerId: 'sample-ext',
            externalId: 'ITEM-2',
            title: 'Rain Track',
            contentRating: 'adult',
            creators: ['Circle Rain'],
            description: 'Field recording.',
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }
      if (url === '/api/v1/requests' && init?.method === 'POST') {
        capturedRequestBody = JSON.parse(String(init.body));
        return new Response(JSON.stringify({ remoteRequestId: 'req-1' }), {
          status: 202,
          headers: { 'Content-Type': 'application/json' },
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    render(
      <ArrBrowseView appName="Phonarr" username="alice" onOpenExtensions={vi.fn()} />,
    );

    const coverImg = await screen.findByRole('img', { name: 'First Item' });
    expect(coverImg).toHaveAttribute('src', '/api/v1/catalog/cover/opaque-token-1');

    fireEvent.change(screen.getByLabelText('Search catalog'), { target: { value: 'rain' } });
    fireEvent.click(screen.getByRole('button', { name: 'Search' }));

    fireEvent.click(await screen.findByText('Rain Track'));
    expect(await screen.findByText('Field recording.')).toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: 'Download' }));
    await waitFor(() =>
      expect(capturedRequestBody).toEqual({
        providerId: 'sample-ext',
        externalId: 'ITEM-2',
        title: 'Rain Track',
        requestedBy: 'alice',
        creators: ['Circle Rain'],
        tags: [],
        options: { isAdult: true },
      }),
    );
    expect(await screen.findByRole('status')).toHaveTextContent('Queued "Rain Track" for download.');
  });

  it('keeps Previous button visible on empty page 2 and disables Next when hasMore is false', async () => {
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
            items: [{ providerId: 'ext-1', externalId: 'A', title: 'Page One Item', contentRating: 'safe' }],
            hasMore: true,
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }
      if (url.includes('page=2')) {
        return new Response(
          JSON.stringify({
            items: [],
            hasMore: false,
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    render(<ArrBrowseView appName="Phonarr" onOpenExtensions={vi.fn()} />);
    expect(await screen.findByText('Page One Item')).toBeInTheDocument();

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
            items: [{ providerId: 'fast-ext', externalId: 'F-1', title: 'Fast Result', contentRating: 'safe' }],
            hasMore: false,
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    render(<ArrBrowseView appName="Inkarr" onOpenExtensions={vi.fn()} />);
    const select = await screen.findByLabelText('Provider');
    fireEvent.change(select, { target: { value: 'fast-ext' } });

    expect(await screen.findByText('Fast Result')).toBeInTheDocument();

    resolveSlowFirst(
      new Response(
        JSON.stringify({
          items: [{ providerId: 'slow-ext', externalId: 'S-1', title: 'Stale Slow Result', contentRating: 'safe' }],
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

    render(<ArrBrowseView appName="Inkarr" username="bob" onOpenExtensions={vi.fn()} />);
    fireEvent.click(await screen.findByText('Sample Work'));

    const firstDialog = screen.getByRole('dialog');
    expect(await within(firstDialog).findByRole('alert')).toHaveTextContent('Upstream unavailable');
    fireEvent.click(within(firstDialog).getByRole('button', { name: 'Close' }));

    failDetail = false;
    fireEvent.click(screen.getByText('Sample Work'));
    const secondDialog = screen.getByRole('dialog');
    const downloadButton = await within(secondDialog).findByRole('button', { name: 'Download' });
    fireEvent.click(downloadButton);

    expect(await within(secondDialog).findByRole('alert')).toHaveTextContent('Queue is full');
    expect(capturedBody).toEqual({
      providerId: 'ext-1',
      externalId: 'W-1',
      title: 'Sample Work',
      requestedBy: 'bob',
      creators: ['Author A'],
      tags: ['slice-of-life'],
      options: { isAdult: false },
    });
  });

  it('ignores stale in-flight download resolution when switching items or closing modal', async () => {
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

    render(<ArrBrowseView appName="Phonarr" username="alice" onOpenExtensions={vi.fn()} />);

    // Open Item A, start download, close, and switch to Item B before A resolves.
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

    // Start download on Item B, close, reopen Item A, and reject B's stale request.
    fireEvent.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Download' }));
    fireEvent.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Close' }));

    fireEvent.click(screen.getByText('Item A'));
    const reopenedDialogA = screen.getByRole('dialog');
    expect(await within(reopenedDialogA).findByText('Details A')).toBeInTheDocument();
    expect(within(reopenedDialogA).getByRole('button', { name: 'Download' })).toBeEnabled();

    rejectSecondRequest(new ApiError(503, 'Request B failed'));
    await waitFor(() => {
      expect(screen.getByRole('dialog')).toBeInTheDocument();
      expect(within(screen.getByRole('dialog')).getByText('Details A')).toBeInTheDocument();
      expect(within(screen.getByRole('dialog')).queryByRole('alert')).not.toBeInTheDocument();
    });
  });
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
    expect(await screen.findByRole('alert')).toHaveTextContent('Setting "headers" must be valid JSON.');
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
  it('tracks concurrent cancel actions independently with busyIds', async () => {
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
      <ArrQueueView
        username="admin"
        subtitle="Manage jobs"
        searchDescription="Search"
        searchPlaceholder="Query"
        grabLabel="Grab"
        getQueue={vi.fn().mockResolvedValue([])}
        getRequests={vi.fn().mockResolvedValue([
          { id: 'req-1', title: 'Request One', status: 'queued' },
          { id: 'req-2', title: 'Request Two', status: 'queued' },
        ])}
        cancelRequest={cancelRequest}
        searchReleases={vi.fn()}
        createRequest={vi.fn()}
      />,
    );

    const cancelOne = await screen.findByRole('button', { name: 'Cancel request Request One' });
    const cancelTwo = screen.getByRole('button', { name: 'Cancel request Request Two' });

    fireEvent.click(cancelOne);
    fireEvent.click(cancelTwo);
    expect(cancelOne).toBeDisabled();
    expect(cancelTwo).toBeDisabled();

    resolveFirst({ id: 'req-1', title: 'Request One', status: 'queued' });
    await waitFor(() => {
      expect(cancelOne).toBeEnabled();
      expect(cancelTwo).toBeDisabled();
    });

    resolveSecond({ id: 'req-2', title: 'Request Two', status: 'queued' });
    await waitFor(() => {
      expect(cancelOne).toBeEnabled();
      expect(cancelTwo).toBeEnabled();
    });
  });
});
