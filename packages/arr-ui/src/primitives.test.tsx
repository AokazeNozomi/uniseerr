import { act, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { BookOpen } from 'lucide-react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ArrAppShell } from './AppShell';
import { buildAppUrl, parseAppLocation } from './router';
import { SearchableSelect } from './SearchableSelect';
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

    // Clearable button clears current selection.
    fireEvent.click(screen.getByRole('button', { name: 'Clear source' }));
    expect(onChange).toHaveBeenCalledWith('');

    // Open with ArrowDown and confirm grouping headers order.
    fireEvent.keyDown(trigger, { key: 'ArrowDown' });
    const listbox = screen.getByRole('listbox', { name: 'Source' });
    const groupHeaders = within(listbox)
      .getAllByRole('presentation')
      .map((el) => el.textContent);
    expect(groupHeaders).toEqual(['Downloadable', 'Metadata Only']);

    // Filter options via search input.
    const combobox = screen.getByRole('combobox', { name: 'Search Source' });
    fireEvent.change(combobox, { target: { value: 'source' } });
    expect(within(listbox).queryByRole('option', { name: 'AniList' })).not.toBeInTheDocument();
    expect(within(listbox).getByRole('option', { name: 'Alpha Source' })).toBeInTheDocument();
    expect(within(listbox).getByRole('option', { name: 'Beta Source' })).toBeInTheDocument();

    // Move down to Beta Source and press Enter to select.
    fireEvent.keyDown(combobox, { key: 'ArrowDown' });
    fireEvent.keyDown(combobox, { key: 'Enter' });
    expect(onChange).toHaveBeenLastCalledWith('dl-2');
    expect(screen.queryByRole('listbox')).not.toBeInTheDocument();
    expect(trigger).toHaveFocus();

    // Escape closes without selecting.
    fireEvent.click(trigger);
    const reopened = screen.getByRole('combobox', { name: 'Search Source' });
    fireEvent.change(reopened, { target: { value: 'zzz-missing' } });
    expect(screen.getByText('No matching options.')).toBeInTheDocument();
    fireEvent.keyDown(reopened, { key: 'Escape' });
    expect(screen.queryByRole('listbox')).not.toBeInTheDocument();

    // Click outside closes popover.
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

describe('History API routing', () => {
  beforeEach(() => {
    window.history.replaceState(null, '', '/');
  });

  it('parses known paths and falls back unknown paths to /library', () => {
    expect(parseAppLocation('/extensions', '?page=2')).toEqual({
      tab: 'extensions',
      params: expect.any(URLSearchParams),
      isCanonical: true,
    });
    expect(parseAppLocation('/unknown/route', '?x=1').tab).toBe('library');
    expect(parseAppLocation('/unknown/route').isCanonical).toBe(false);
    expect(buildAppUrl('browse', { provider: 'ext-1', empty: '' })).toBe('/browse?provider=ext-1');
  });

  it('syncs ArrAppShell tabs with History API, popstate, unknown path fallback, and accent theme', async () => {
    window.history.replaceState(null, '', '/does-not-exist');

    render(
      <ArrAppShell
        appName="Phonarr"
        libraryNoun="audio"
        accent="amber"
        queueCount={3}
        reviewCount={2}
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
        renderBrowse={() => <div>Browse Content</div>}
        renderQueue={() => <div>Queue Content</div>}
        renderExtensions={() => <div>Extensions Content</div>}
        renderSettings={() => <div>Settings Content</div>}
      />,
    );

    expect(await screen.findByText('Library Content')).toBeInTheDocument();
    expect(window.location.pathname).toBe('/library');
    expect(document.documentElement.dataset.accent).toBe('amber');
    expect(screen.queryByText('Beta')).not.toBeInTheDocument();

    const extensionsButtons = screen.getAllByRole('button', { name: /Extensions/ });
    expect(extensionsButtons[0]).toHaveTextContent('2');
    fireEvent.click(extensionsButtons[0]);
    expect(await screen.findByText('Extensions Content')).toBeInTheDocument();
    expect(window.location.pathname).toBe('/extensions');

    act(() => {
      window.history.pushState(null, '', '/queue?tab=history');
      window.dispatchEvent(new PopStateEvent('popstate'));
    });
    await waitFor(() => expect(screen.getByText('Queue Content')).toBeInTheDocument());
    expect(window.location.search).toBe('?tab=history');
  });
});
