import { render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { SettingsView } from './SettingsView';
import { jsonResponse } from '../test/http_fixtures';

const TOGGLE_LABEL = 'Automatically fetch AniList metadata';

describe('SettingsView', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
  });

  it('shows env-configured endpoints and paths as read-only, tracks isDirty, uses ToggleSwitch, and persists autoHydrateAniList without hydration copy', async () => {
    const user = userEvent.setup();
    let savedBody: unknown = null;

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/system/summary') {
        return jsonResponse({
          configDir: '/config',
          dataDir: '/data',
          mangaDir: '/data/media/manga',
          doujinshiDir: '/data/doujinshi',
          runnerUrl: 'http://inkarr-runner:8093',
          runnerTokenConfigured: true,
          prowlarrUrl: 'http://prowlarr:9696',
          prowlarrApiKeyConfigured: true,
          sabnzbdUrl: 'http://sabnzbd:8080',
          sabnzbdApiKeyConfigured: true,
          qbittorrentUrl: 'http://qbittorrent:8080',
          qbittorrentUsernameConfigured: true,
          qbittorrentPasswordConfigured: true,
          komgaUrl: 'http://komga:25600',
          komgaApiKeyConfigured: true,
          komgaLibraryId: 'lib-123',
          webhookUrl: 'http://uniseerr:8080/api/webhooks/fulfillment/inkarr-1',
          webhookSecretConfigured: true,
        });
      }
      if (url === '/api/v1/settings' && (!init?.method || init.method === 'GET')) {
        return jsonResponse({
          settings: {
            autoHydrateAniList: 'false',
          },
        });
      }
      if (url === '/api/v1/settings' && init?.method === 'PUT') {
        savedBody = JSON.parse(String(init.body));
        return jsonResponse({
          settings: {
            autoHydrateAniList: 'true',
          },
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    const { container } = render(<SettingsView />);

    expect(await screen.findByText('RUNNER_URL')).toBeInTheDocument();
    expect(screen.getByText('PROWLARR_URL')).toBeInTheDocument();
    expect(screen.getByText('SABNZBD_URL')).toBeInTheDocument();
    expect(screen.getByText('QBITTORRENT_URL')).toBeInTheDocument();
    expect(screen.getByText('KOMGA_URL')).toBeInTheDocument();
    expect(screen.getByText('WEBHOOK_URL')).toBeInTheDocument();
    expect(screen.getByText('MANGA_DIR')).toBeInTheDocument();
    expect(screen.getByText('DOUJINSHI_DIR')).toBeInTheDocument();
    expect(screen.getByText('/data/doujinshi')).toBeInTheDocument();

    // No editable text inputs, no redundant API Docs button, no hydration jargon
    expect(screen.queryAllByRole('textbox')).toHaveLength(0);
    expect(screen.queryByRole('link', { name: /API Docs/i })).not.toBeInTheDocument();
    expect(screen.queryByLabelText('Prefer CBZ packaging')).not.toBeInTheDocument();
    expect(screen.queryByText('Unsaved changes')).not.toBeInTheDocument();
    expect(container.textContent).not.toMatch(/hydrat/i);

    const toggle = screen.getByRole('switch', { name: TOGGLE_LABEL });
    expect(toggle).toHaveAttribute('aria-checked', 'false');

    await user.click(toggle);
    expect(toggle).toHaveAttribute('aria-checked', 'true');
    expect(screen.getByText('Unsaved changes')).toBeInTheDocument();

    await user.click(screen.getByRole('button', { name: 'Save Settings' }));

    await waitFor(() => {
      expect(savedBody).toEqual({
        settings: {
          autoHydrateAniList: 'true',
        },
      });
    });
    expect(await screen.findByText('Settings saved.')).toBeInTheDocument();
    expect(screen.queryByText('Unsaved changes')).not.toBeInTheDocument();
  });

  it('defaults autoHydrateAniList to enabled when settings are empty', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/system/summary') {
        return jsonResponse({
          configDir: '/config',
          dataDir: '/data',
          mangaDir: '/data/media/manga',
          doujinshiDir: '/data/doujinshi',
        });
      }
      if (url === '/api/v1/settings') {
        return jsonResponse({ settings: {} });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    render(<SettingsView />);

    expect(await screen.findByRole('switch', { name: TOGGLE_LABEL })).toHaveAttribute(
      'aria-checked',
      'true',
    );
  });

  it('mirrors KomgaNotifier.isConfigured for Komga library ID and basic auth credentials', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/system/summary') {
        return jsonResponse({
          configDir: '/config',
          dataDir: '/data',
          mangaDir: '/data/media/manga',
          doujinshiDir: '/data/doujinshi',
          komgaUrl: 'http://komga:25600',
          komgaApiKeyConfigured: true,
          komgaLibraryId: null,
        });
      }
      if (url === '/api/v1/settings') {
        return jsonResponse({ settings: {} });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    const { unmount } = render(<SettingsView />);

    expect(await screen.findByText('Incomplete')).toBeInTheDocument();
    expect(screen.getByText('http://komga:25600 — KOMGA_LIBRARY_ID missing')).toBeInTheDocument();
    unmount();

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/system/summary') {
        return jsonResponse({
          configDir: '/config',
          dataDir: '/data',
          mangaDir: '/data/media/manga',
          doujinshiDir: '/data/doujinshi',
          komgaUrl: 'http://komga:25600',
          komgaApiKeyConfigured: false,
          komgaUsernameConfigured: true,
          komgaPasswordConfigured: true,
          komgaLibraryId: 'lib-123',
        });
      }
      if (url === '/api/v1/settings') {
        return jsonResponse({ settings: {} });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    render(<SettingsView />);

    expect(await screen.findByText('Connected')).toBeInTheDocument();
    expect(screen.queryByText('Incomplete')).not.toBeInTheDocument();
  });

  it('disables the metadata toggle and Refresh button while saving', async () => {
    const user = userEvent.setup();
    let resolveSave!: (value: Response) => void;
    const savePromise = new Promise<Response>((resolve) => {
      resolveSave = resolve;
    });

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/system/summary') {
        return jsonResponse({
          configDir: '/config',
          dataDir: '/data',
          mangaDir: '/data/media/manga',
          doujinshiDir: '/data/doujinshi',
        });
      }
      if (url === '/api/v1/settings' && (!init?.method || init.method === 'GET')) {
        return jsonResponse({ settings: { autoHydrateAniList: 'false' } });
      }
      if (url === '/api/v1/settings' && init?.method === 'PUT') {
        return savePromise;
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    render(<SettingsView />);

    const toggle = await screen.findByRole('switch', { name: TOGGLE_LABEL });
    const refreshButton = screen.getByRole('button', { name: 'Refresh' });
    await user.click(toggle);
    await user.click(screen.getByRole('button', { name: 'Save Settings' }));

    expect(toggle).toBeDisabled();
    expect(refreshButton).toBeDisabled();
    expect(screen.getByRole('button', { name: 'Saving…' })).toBeDisabled();

    resolveSave(jsonResponse({ settings: { autoHydrateAniList: 'true' } }));

    expect(await screen.findByText('Settings saved.')).toBeInTheDocument();
    expect(toggle).toBeEnabled();
    expect(refreshButton).toBeEnabled();
  });

  it('cancels stale in-flight refresh when saving so saved settings are not overwritten', async () => {
    const user = userEvent.setup();
    let settingsGetCount = 0;
    let resolveStaleRefresh!: (value: Response) => void;
    const staleRefreshPromise = new Promise<Response>((resolve) => {
      resolveStaleRefresh = resolve;
    });

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/system/summary') {
        return jsonResponse({
          configDir: '/config',
          dataDir: '/data',
          mangaDir: '/data/media/manga',
          doujinshiDir: '/data/doujinshi',
        });
      }
      if (url === '/api/v1/settings' && (!init?.method || init.method === 'GET')) {
        settingsGetCount += 1;
        if (settingsGetCount === 1) {
          return jsonResponse({ settings: { autoHydrateAniList: 'false' } });
        }
        return staleRefreshPromise;
      }
      if (url === '/api/v1/settings' && init?.method === 'PUT') {
        return jsonResponse({ settings: { autoHydrateAniList: 'true' } });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    render(<SettingsView />);

    const toggle = await screen.findByRole('switch', { name: TOGGLE_LABEL });
    expect(toggle).toHaveAttribute('aria-checked', 'false');

    await user.click(screen.getByRole('button', { name: 'Refresh' }));
    await user.click(toggle);
    await user.click(screen.getByRole('button', { name: 'Save Settings' }));

    expect(await screen.findByText('Settings saved.')).toBeInTheDocument();
    expect(toggle).toHaveAttribute('aria-checked', 'true');
    expect(screen.getByRole('button', { name: 'Refresh' })).toBeEnabled();

    let markTextCompleted!: () => void;
    const textCompleted = new Promise<void>((resolve) => {
      markTextCompleted = resolve;
    });
    const staleResponse = jsonResponse({ settings: { autoHydrateAniList: 'false' } });
    const originalText = staleResponse.text.bind(staleResponse);
    staleResponse.text = async () => {
      const body = await originalText();
      markTextCompleted();
      return body;
    };

    resolveStaleRefresh(staleResponse);
    await staleRefreshPromise;
    await textCompleted;
    await Promise.resolve();
    await Promise.resolve();
    expect(toggle).toHaveAttribute('aria-checked', 'true');
    expect(screen.getByRole('button', { name: 'Refresh' })).toBeEnabled();
  });

  it('persists chapterMonitorIntervalDays and autoMonitorManga with default off', async () => {
    const user = userEvent.setup();
    let savedBody: unknown = null;

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/system/summary') {
        return jsonResponse({
          configDir: '/config',
          dataDir: '/data',
          mangaDir: '/data/media/manga',
          doujinshiDir: '/data/doujinshi',
        });
      }
      if (url === '/api/v1/settings' && (!init?.method || init.method === 'GET')) {
        return jsonResponse({ settings: {} });
      }
      if (url === '/api/v1/settings' && init?.method === 'PUT') {
        savedBody = JSON.parse(String(init.body));
        return jsonResponse(savedBody);
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    const { container } = render(<SettingsView />);

    const cadence = await screen.findByLabelText('Chapter Monitor Cadence');
    const autoMonitor = screen.getByRole('switch', {
      name: 'Auto-monitor new multi-chapter manga',
    });
    expect(cadence).toHaveValue('7');
    expect(autoMonitor).toHaveAttribute('aria-checked', 'false');
    expect(container.textContent).not.toMatch(/hydrat/i);

    await user.selectOptions(cadence, '14');
    await user.click(autoMonitor);
    expect(screen.getByText('Unsaved changes')).toBeInTheDocument();

    await user.click(screen.getByRole('button', { name: 'Save Settings' }));
    await waitFor(() => {
      expect(savedBody).toEqual({
        settings: {
          chapterMonitorIntervalDays: '14',
          autoMonitorManga: 'true',
        },
      });
    });
    expect(await screen.findByText('Settings saved.')).toBeInTheDocument();
  });
});
