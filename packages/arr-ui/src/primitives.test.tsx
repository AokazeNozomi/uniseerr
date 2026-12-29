import { act, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { BookOpen } from 'lucide-react';
import { Navigate } from 'react-router-dom';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ArrAppShell } from './AppShell';
import {
  ApiError,
  ConfirmDialog as PrimitiveConfirmDialog,
  createApiClient,
  formatTimestamp,
  ImageLightbox as PrimitiveImageLightbox,
  Modal as PrimitiveModal,
  RouteErrorBoundary,
  SearchableSelect as PrimitiveSearchableSelect,
  ToastProvider as PrimitiveToastProvider,
  ToggleSwitch as BareToggleSwitch,
  ToggleSwitchCard,
  useToast as usePrimitiveToast,
} from './primitives';
import { SearchableSelect } from './SearchableSelect';
import { createMockArrApi, renderWithProviders } from './test/renderWithProviders';
import { ToastProvider, useToast } from './Toast';
import { ConfirmDialog, ImageLightbox, SlideOverDrawer, ToggleSwitch } from './ui';

interface NodeFsModule {
  readdirSync(dir: string): string[];
  readFileSync(file: string, encoding: 'utf8'): string;
  statSync(target: string): { isDirectory(): boolean };
}

interface NodePathModule {
  join(...segments: string[]): string;
  relative(from: string, to: string): string;
  resolve(...segments: string[]): string;
}

function collectSourceFiles(fs: NodeFsModule, path: NodePathModule, dir: string): string[] {
  const results: string[] = [];
  for (const entry of fs.readdirSync(dir)) {
    const full = path.join(dir, entry);
    if (fs.statSync(full).isDirectory()) {
      results.push(...collectSourceFiles(fs, path, full));
    } else if (/\.(ts|tsx|css)$/.test(entry)) {
      results.push(full);
    }
  }
  return results;
}

describe('design hygiene guards', () => {
  it('contains zero legacy banned color tokens and zero forbidden sync jargon in packages/arr-ui/src', async () => {
    const fsModuleName = 'node:fs';
    const pathModuleName = 'node:path';
    const fs = (await import(/* @vite-ignore */ fsModuleName)) as NodeFsModule;
    const path = (await import(/* @vite-ignore */ pathModuleName)) as NodePathModule;
    const cwd = (globalThis as { process?: { cwd(): string } }).process?.cwd() ?? '.';

    const bannedTerms = [
      'ind' + 'igo',
      'vio' + 'let',
      'pur' + 'ple',
      'fuch' + 'sia',
      '#636' + '6f1',
      '#8b5' + 'cf6',
      'hyd' + 'rat',
    ];
    const pattern = new RegExp(bannedTerms.join('|'), 'i');
    const srcDir = path.resolve(cwd, 'src');
    const files = collectSourceFiles(fs, path, srcDir);
    expect(files.length).toBeGreaterThan(5);

    const violations: string[] = [];
    for (const file of files) {
      const content = fs.readFileSync(file, 'utf8');
      const lines = content.split(/\r?\n/);
      lines.forEach((line, index) => {
        const match = pattern.exec(line);
        if (match) {
          violations.push(`${path.relative(srcDir, file)}:${index + 1} (${match[0]})`);
        }
      });
    }
    expect(violations).toEqual([]);
  });
});

describe('SearchableSelect', () => {
  it('supports grouping, filtering, keyboard navigation, selection, clear, and click-outside', () => {
    const onChange = vi.fn();
    render(
      <div>
        <button type="button">Outside</button>
        <SearchableSelect
          ariaLabel="Source"
          clearable
          clearLabel="Clear source"
          value="meta-1"
          onChange={onChange}
          options={[
            { value: 'dl-1', label: 'Alpha Source', group: 'Downloadable' },
            { value: 'dl-2', label: 'Beta Source', group: 'Downloadable' },
            { value: 'meta-1', label: 'AniList', group: 'Metadata Only' },
          ]}
        />
      </div>,
    );

    const trigger = screen.getByRole('button', { name: 'Source' });
    expect(trigger).toHaveTextContent('AniList');

    fireEvent.click(screen.getByRole('button', { name: 'Clear source' }));
    expect(onChange).toHaveBeenCalledWith('');

    fireEvent.keyDown(trigger, { key: 'ArrowDown' });
    const listbox = screen.getByRole('listbox', { name: 'Source' });
    const groupHeaders = within(listbox)
      .getAllByRole('presentation')
      .map((el) => el.textContent);
    expect(groupHeaders).toEqual(['Downloadable', 'Metadata Only']);

    const combobox = screen.getByRole('combobox', { name: 'Search Source' });
    fireEvent.change(combobox, { target: { value: 'source' } });
    expect(within(listbox).queryByRole('option', { name: 'AniList' })).not.toBeInTheDocument();
    expect(within(listbox).getByRole('option', { name: 'Alpha Source' })).toBeInTheDocument();
    expect(within(listbox).getByRole('option', { name: 'Beta Source' })).toBeInTheDocument();

    fireEvent.keyDown(combobox, { key: 'ArrowDown' });
    fireEvent.keyDown(combobox, { key: 'Enter' });
    expect(onChange).toHaveBeenLastCalledWith('dl-2');
    expect(screen.queryByRole('listbox')).not.toBeInTheDocument();
    expect(trigger).toHaveFocus();

    fireEvent.click(trigger);
    const reopened = screen.getByRole('combobox', { name: 'Search Source' });
    fireEvent.change(reopened, { target: { value: 'zzz-missing' } });
    expect(screen.getByText('No matching options.')).toBeInTheDocument();
    fireEvent.keyDown(reopened, { key: 'Escape' });
    expect(screen.queryByRole('listbox')).not.toBeInTheDocument();

    fireEvent.click(trigger);
    expect(screen.getByRole('listbox', { name: 'Source' })).toBeInTheDocument();
    fireEvent.mouseDown(screen.getByRole('button', { name: 'Outside' }));
    expect(screen.queryByRole('listbox')).not.toBeInTheDocument();
  });
});

describe('UI primitives', () => {
  afterEach(() => {
    vi.useRealTimers();
  });

  it('toggles ToggleSwitch via role="switch" button', () => {
    const onChange = vi.fn();
    render(
      <ToggleSwitch
        label="Prefer lossless"
        description="Favor FLAC releases"
        checked={false}
        onChange={onChange}
      />,
    );
    const control = screen.getByRole('switch', { name: 'Prefer lossless' });
    expect(control).toHaveAttribute('aria-checked', 'false');
    fireEvent.click(control);
    expect(onChange).toHaveBeenCalledWith(true);
  });

  it('renders ConfirmDialog and SlideOverDrawer with cancel/confirm/close callbacks', () => {
    const onCancel = vi.fn();
    const onConfirm = vi.fn();
    const onCloseDrawer = vi.fn();

    const { rerender } = render(
      <ConfirmDialog
        title="Delete item?"
        description="This action cannot be undone."
        confirmLabel="Delete"
        onCancel={onCancel}
        onConfirm={onConfirm}
      />,
    );
    fireEvent.click(screen.getByRole('button', { name: 'Cancel' }));
    expect(onCancel).toHaveBeenCalledTimes(1);
    fireEvent.click(screen.getByRole('button', { name: 'Delete' }));
    expect(onConfirm).toHaveBeenCalledTimes(1);

    rerender(
      <SlideOverDrawer title="Inspect Item" subtitle="Details" onClose={onCloseDrawer}>
        <p>Drawer body</p>
      </SlideOverDrawer>,
    );
    expect(screen.getByText('Drawer body')).toBeInTheDocument();
    fireEvent.keyDown(window, { key: 'Escape' });
    expect(onCloseDrawer).toHaveBeenCalledTimes(1);
  });

  it('navigates ImageLightbox with arrow keys and closes on Escape', () => {
    const onClose = vi.fn();
    render(
      <ImageLightbox
        images={[
          { src: 'https://example.org/1.png', alt: 'First' },
          { src: 'https://example.org/2.png', alt: 'Second' },
        ]}
        onClose={onClose}
      />,
    );
    expect(screen.getByText('1 / 2')).toBeInTheDocument();
    expect(screen.getByRole('img', { name: 'First' })).toBeInTheDocument();

    fireEvent.keyDown(window, { key: 'ArrowRight' });
    expect(screen.getByText('2 / 2')).toBeInTheDocument();
    expect(screen.getByRole('img', { name: 'Second' })).toBeInTheDocument();

    fireEvent.keyDown(window, { key: 'ArrowLeft' });
    expect(screen.getByText('1 / 2')).toBeInTheDocument();

    fireEvent.keyDown(window, { key: 'Escape' });
    expect(onClose).toHaveBeenCalledTimes(1);
  });

  it('closes only the topmost stacked dialog when Escape is pressed', () => {
    const onCloseDrawer = vi.fn();
    const onCancelConfirm = vi.fn();

    render(
      <>
        <SlideOverDrawer title="Work Detail" onClose={onCloseDrawer}>
          <p>Drawer body</p>
        </SlideOverDrawer>
        <ConfirmDialog
          title="Delete item?"
          description="Confirm removal."
          onCancel={onCancelConfirm}
          onConfirm={vi.fn()}
        />
      </>,
    );

    fireEvent.keyDown(window, { key: 'Escape' });
    expect(onCancelConfirm).toHaveBeenCalledTimes(1);
    expect(onCloseDrawer).not.toHaveBeenCalled();
  });

  it('shows, dismisses, and auto-expires toasts cleanly', () => {
    vi.useFakeTimers();
    function Trigger() {
      const toast = useToast();
      return (
        <button type="button" onClick={() => toast.success('Saved item', 2000)}>
          Notify
        </button>
      );
    }

    render(
      <ToastProvider>
        <Trigger />
      </ToastProvider>,
    );

    fireEvent.click(screen.getByRole('button', { name: 'Notify' }));
    expect(screen.getByRole('status')).toHaveTextContent('Saved item');

    act(() => {
      vi.advanceTimersByTime(2000);
    });
    expect(screen.queryByRole('status')).not.toBeInTheDocument();
  });
});

describe('React Router navigation & ArrAppShell', () => {
  it('syncs ArrAppShell nav links, live badges, unknown path fallback, and accent theme', async () => {
    const api = createMockArrApi({
      getAuthStatus: vi.fn().mockResolvedValue({
        initialized: true,
        authenticated: true,
        username: 'admin',
      }),
      getQueue: vi.fn().mockResolvedValue([
        { id: '1', title: 'J1', kind: 'dl', status: 'running' },
      ]),
      getRequests: vi.fn().mockResolvedValue([
        { id: 'r1', title: 'R1', status: 'queued' },
        { id: 'r2', title: 'R2', status: 'queued' },
      ]),
      getExtensions: vi.fn().mockResolvedValue([
        {
          id: 'e1',
          repoId: 'repo',
          name: 'E1',
          version: '1.0.0',
          sha256: 'a'.repeat(64),
          trustStatus: 'digest_changed',
          bundleUrl: 'https://example.org/e1.px',
          installed: true,
          enabled: false,
          capabilities: [],
        },
        {
          id: 'e2',
          repoId: 'repo',
          name: 'E2',
          version: '1.0.0',
          sha256: 'b'.repeat(64),
          trustStatus: 'pending_approval',
          bundleUrl: 'https://example.org/e2.px',
          installed: true,
          enabled: false,
          capabilities: [],
        },
      ]),
    });

    const { router } = renderWithProviders(<div />, {
      api,
      initialEntries: ['/does-not-exist'],
      routes: [
        {
          path: '/',
          element: (
            <ArrAppShell
              appName="Phonarr"
              libraryNoun="audio"
              accent="amber"
              AppIcon={BookOpen}
            />
          ),
          children: [
            { path: 'library', element: <div>Library Content</div> },
            { path: 'browse', element: <div>Browse Content</div> },
            { path: 'queue', element: <div>Queue Content</div> },
            { path: 'extensions', element: <div>Extensions Content</div> },
            { path: 'settings', element: <div>Settings Content</div> },
            { path: '*', element: <Navigate to="/library" replace /> },
          ],
        },
      ],
    });

    expect(await screen.findByText('Library Content')).toBeInTheDocument();
    expect(router.state.location.pathname).toBe('/library');
    expect(document.documentElement.dataset.accent).toBe('amber');
    expect(screen.queryByText('Beta')).not.toBeInTheDocument();

    const extensionsLinks = screen.getAllByRole('link', { name: /Extensions/ });
    expect(extensionsLinks[0]).toHaveAttribute('href', '/extensions');
    await waitFor(() => {
      expect(extensionsLinks[0]).toHaveTextContent('2');
      expect(screen.getAllByRole('link', { name: /Queue/ })[0]).toHaveTextContent('3');
    });

    fireEvent.click(extensionsLinks[0]);
    expect(await screen.findByText('Extensions Content')).toBeInTheDocument();
    expect(router.state.location.pathname).toBe('/extensions');
    expect(extensionsLinks[0]).toHaveAttribute('aria-current', 'page');

    await act(async () => {
      await router.navigate('/queue?tab=history');
    });
    await waitFor(() => expect(screen.getByText('Queue Content')).toBeInTheDocument());
    expect(router.state.location.search).toBe('?tab=history');
  });
});

describe('@uniseerr/arr-ui/primitives contract', () => {
  afterEach(() => {
    vi.restoreAllMocks();
    vi.useRealTimers();
  });

  it('supports conditional open prop on Modal, ConfirmDialog, and single-image ImageLightbox', () => {
    const onClose = vi.fn();
    const { rerender } = render(
      <>
        <PrimitiveModal open={false} title="Hidden" size="lg" onClose={onClose}>
          <p>Secret</p>
        </PrimitiveModal>
        <PrimitiveConfirmDialog
          open={false}
          title="Confirm hidden"
          description="Nope"
          onCancel={onClose}
          onConfirm={vi.fn()}
        />
        <PrimitiveImageLightbox
          open={false}
          src="https://example.org/cover.jpg"
          alt="Cover"
          title="Poster"
          onClose={onClose}
        />
      </>,
    );
    expect(screen.queryByRole('dialog')).not.toBeInTheDocument();

    rerender(
      <PrimitiveImageLightbox
        open
        src="https://example.org/cover.jpg"
        alt="Cover"
        title="Poster"
        onClose={onClose}
      />,
    );
    expect(screen.getByText('Poster')).toBeInTheDocument();
    expect(screen.getByRole('img', { name: 'Cover' })).toBeInTheDocument();
    fireEvent.keyDown(window, { key: 'Escape' });
    expect(onClose).toHaveBeenCalledTimes(1);

    rerender(
      <PrimitiveConfirmDialog
        open
        title="Approve request?"
        description="Proceed now."
        tone="primary"
        confirming
        confirmLabel="Approving"
        onCancel={onClose}
        onConfirm={vi.fn()}
      />,
    );
    expect(screen.getByRole('button', { name: 'Approving' })).toBeDisabled();
    expect(screen.getByRole('button', { name: 'Cancel' })).toBeDisabled();
  });

  it('renders bare ToggleSwitch and ToggleSwitchCard cleanly', () => {
    const onToggle = vi.fn();
    render(
      <div>
        <BareToggleSwitch size="sm" label="Compact switch" checked onChange={onToggle} />
        <ToggleSwitchCard
          label="Card switch"
          description="Card helper"
          checked={false}
          onChange={onToggle}
        />
      </div>,
    );

    const compact = screen.getByRole('switch', { name: 'Compact switch' });
    expect(compact).toHaveAttribute('aria-checked', 'true');
    fireEvent.click(compact);
    expect(onToggle).toHaveBeenCalledWith(false);

    const card = screen.getByRole('switch', { name: 'Card switch' });
    expect(card).toHaveAttribute('aria-checked', 'false');
    fireEvent.click(card);
    expect(onToggle).toHaveBeenCalledWith(true);
  });

  it('supports compact right-aligned SearchableSelect', () => {
    const onChange = vi.fn();
    render(
      <PrimitiveSearchableSelect
        ariaLabel="Instance"
        compact
        dropdownAlign="right"
        value="radarr"
        onChange={onChange}
        options={[{ value: 'radarr', label: 'Radarr' }]}
      />,
    );
    const trigger = screen.getByRole('button', { name: 'Instance' });
    fireEvent.click(trigger);
    expect(screen.getByRole('listbox', { name: 'Instance' })).toBeInTheDocument();
  });

  it('supports pushToast(message, tone), role="alert" on errors, and manual dismiss', () => {
    function Trigger() {
      const { pushToast } = usePrimitiveToast();
      return (
        <>
          <button type="button" onClick={() => pushToast('Saved', 'success')}>
            Success
          </button>
          <button type="button" onClick={() => pushToast('Boom', 'error')}>
            Error
          </button>
        </>
      );
    }

    render(
      <PrimitiveToastProvider>
        <Trigger />
      </PrimitiveToastProvider>,
    );

    fireEvent.click(screen.getByRole('button', { name: 'Success' }));
    expect(screen.getByRole('status')).toHaveTextContent('Saved');

    fireEvent.click(screen.getByRole('button', { name: 'Error' }));
    const alert = screen.getByRole('alert');
    expect(alert).toHaveTextContent('Boom');

    fireEvent.click(within(alert).getByRole('button', { name: 'Dismiss notification' }));
    expect(screen.queryByRole('alert')).not.toBeInTheDocument();
  });

  it('recovers RouteErrorBoundary when resetKey changes or Try Again is clicked', () => {
    const consoleErrorSpy = vi.spyOn(console, 'error').mockImplementation(() => {});
    const onReset = vi.fn();

    function FlakyChild({ shouldThrow }: { shouldThrow: boolean }) {
      if (shouldThrow) {
        throw new Error('Route exploded');
      }
      return <div>Healthy route</div>;
    }

    const { rerender } = render(
      <RouteErrorBoundary resetKey="/broken" title="Page failed" onReset={onReset}>
        <FlakyChild shouldThrow />
      </RouteErrorBoundary>,
    );

    expect(screen.getByRole('alert')).toHaveTextContent('Page failed');
    expect(screen.getByRole('alert')).toHaveTextContent('Route exploded');

    rerender(
      <RouteErrorBoundary resetKey="/healthy" title="Page failed" onReset={onReset}>
        <FlakyChild shouldThrow={false} />
      </RouteErrorBoundary>,
    );
    expect(screen.getByText('Healthy route')).toBeInTheDocument();

    rerender(
      <RouteErrorBoundary resetKey="/broken-again" title="Page failed" onReset={onReset}>
        <FlakyChild shouldThrow />
      </RouteErrorBoundary>,
    );
    fireEvent.click(screen.getByRole('button', { name: 'Try Again' }));
    expect(onReset).toHaveBeenCalledTimes(1);
    consoleErrorSpy.mockRestore();
  });

  it('formats timestamps and invokes onUnauthorized via createApiClient', async () => {
    expect(formatTimestamp(undefined)).toBeNull();
    expect(formatTimestamp('not-a-date')).toBeNull();
    expect(formatTimestamp('2026-12-29T12:00:00Z')).toEqual(expect.any(String));

    const onUnauthorized = vi.fn();
    vi.spyOn(globalThis, 'fetch').mockResolvedValue(
      new Response(JSON.stringify({ error: { code: 'unauth', message: 'Expired' } }), {
        status: 401,
        headers: { 'Content-Type': 'application/json' },
      }),
    );

    const client = createApiClient({
      baseUrl: 'https://example.org',
      onUnauthorized,
    });
    await expect(client.requestJson('/api/v1/requests')).rejects.toMatchObject({
      name: 'ApiError',
      status: 401,
      code: 'unauth',
      message: 'Expired',
    } satisfies Partial<ApiError>);
    expect(onUnauthorized).toHaveBeenCalledWith('https://example.org/api/v1/requests');
  });
});
