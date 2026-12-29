import { screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { jsonResponse } from '../test/http_fixtures';
import { renderWithProviders } from '../test/renderWithProviders';
import { SettingsView } from './SettingsView';

describe('SettingsView', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
  });

  it('uses ToggleSwitches, tracks isDirty state, disables Save when clean, omits redundant docs link, and persists runtime settings only', async () => {
    const user = userEvent.setup();
    let savedBody: unknown = null;

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/system/summary') {
        return jsonResponse({
          configDir: '/config',
          dataDir: '/data',
          asmrDir: '/data/media/asmr',
          doujinshiDir: '/data/doujinshi',
          runnerUrl: 'http://phonarr-runner:8091',
          runnerTokenConfigured: true,
          prowlarrUrl: 'http://prowlarr:9696',
          prowlarrApiKeyConfigured: true,
          sabnzbdUrl: 'http://sabnzbd:8080',
          sabnzbdApiKeyConfigured: true,
          qbittorrentUrl: 'http://qbittorrent:8080',
          qbittorrentUsernameConfigured: true,
          qbittorrentPasswordConfigured: true,
          jellyfinUrl: 'http://jellyfin:8096',
          jellyfinApiKeyConfigured: true,
          keigosubUrl: 'http://keigosub:8492',
          keigosubApiKeyConfigured: false,
          webhookUrl: 'http://uniseerr:8080/api/webhooks/fulfillment/phonarr-1',
          webhookSecretConfigured: true,
        });
      }
      if (url === '/api/v1/settings' && (!init?.method || init.method === 'GET')) {
        return jsonResponse({
          settings: {
            preferLossless: 'true',
            transcodeWavToFlac: 'false',
            defaultLrcMode: 'bilingual',
          },
        });
      }
      if (url === '/api/v1/settings' && init?.method === 'PUT') {
        savedBody = JSON.parse(String(init.body));
        return jsonResponse({
          settings: {
            preferLossless: 'false',
            transcodeWavToFlac: 'true',
            defaultLrcMode: 'en-only',
          },
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    renderWithProviders(<SettingsView />);

    expect(await screen.findByText('PROWLARR_URL')).toBeInTheDocument();
    expect(screen.getByText('SABNZBD_URL')).toBeInTheDocument();
    expect(screen.getByText('QBITTORRENT_URL')).toBeInTheDocument();
    expect(screen.getByText('JELLYFIN_URL')).toBeInTheDocument();
    expect(screen.getByText('KEIGOSUB_URL')).toBeInTheDocument();
    expect(screen.getByText('WEBHOOK_URL')).toBeInTheDocument();
    expect(screen.getByText('ASMR_DIR')).toBeInTheDocument();
    expect(screen.getByText('DOUJINSHI_DIR')).toBeInTheDocument();

    expect(screen.queryAllByRole('textbox')).toHaveLength(0);
    expect(screen.queryByRole('link', { name: /Documentation|API Docs/i })).not.toBeInTheDocument();
    expect(screen.queryByText('Unsaved changes')).not.toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Save Settings' })).toBeDisabled();

    const losslessSwitch = screen.getByRole('switch', { name: 'Prefer lossless releases' });
    const transcodeSwitch = screen.getByRole('switch', { name: 'Transcode WAV to FLAC' });
    expect(losslessSwitch).toHaveAttribute('aria-checked', 'true');
    expect(transcodeSwitch).toHaveAttribute('aria-checked', 'false');

    await user.click(losslessSwitch);
    expect(screen.getByText('Unsaved changes')).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Save Settings' })).toBeEnabled();
    expect(losslessSwitch).toHaveAttribute('aria-checked', 'false');

    await user.click(transcodeSwitch);
    expect(transcodeSwitch).toHaveAttribute('aria-checked', 'true');

    await user.selectOptions(screen.getByLabelText('Default LRC Mode'), 'en-only');
    await user.click(screen.getByRole('button', { name: 'Save Settings' }));

    await waitFor(() => {
      expect(savedBody).toEqual({
        settings: {
          preferLossless: 'false',
          transcodeWavToFlac: 'true',
          defaultLrcMode: 'en-only',
        },
      });
    });
    expect(await screen.findByRole('status')).toHaveTextContent('Settings saved.');
    expect(screen.queryByText('Unsaved changes')).not.toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Save Settings' })).toBeDisabled();
  });

  it('defaults Transcode WAV to FLAC to checked when settings are empty', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/system/summary') {
        return jsonResponse({
          configDir: '/config',
          dataDir: '/data',
          asmrDir: '/data/media/asmr',
          doujinshiDir: '/data/doujinshi',
        });
      }
      if (url === '/api/v1/settings') {
        return jsonResponse({ settings: {} });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    renderWithProviders(<SettingsView />);

    const transcodeSwitch = await screen.findByRole('switch', { name: 'Transcode WAV to FLAC' });
    expect(transcodeSwitch).toHaveAttribute('aria-checked', 'true');
  });

  it('cancels an in-flight refresh when saving so stale responses cannot overwrite saved state', async () => {
    const user = userEvent.setup();
    let getCount = 0;
    let resolveStaleRefresh!: (value: Response) => void;

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/system/summary') {
        return jsonResponse({
          configDir: '/config',
          dataDir: '/data',
          asmrDir: '/data/media/asmr',
          doujinshiDir: '/data/doujinshi',
        });
      }
      if (url === '/api/v1/settings' && (!init?.method || init.method === 'GET')) {
        getCount += 1;
        if (getCount === 1) {
          return jsonResponse({
            settings: {
              preferLossless: 'true',
              transcodeWavToFlac: 'true',
              defaultLrcMode: 'bilingual',
            },
          });
        }
        return new Promise<Response>((resolve) => {
          resolveStaleRefresh = resolve;
        });
      }
      if (url === '/api/v1/settings' && init?.method === 'PUT') {
        return jsonResponse({
          settings: {
            preferLossless: 'true',
            transcodeWavToFlac: 'true',
            defaultLrcMode: 'en-only',
          },
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    renderWithProviders(<SettingsView />);
    const modeSelect = await screen.findByLabelText('Default LRC Mode');
    expect(modeSelect).toHaveValue('bilingual');

    await user.click(screen.getByRole('button', { name: 'Refresh' }));
    await user.selectOptions(modeSelect, 'en-only');
    await user.click(screen.getByRole('button', { name: 'Save Settings' }));

    expect(await screen.findByRole('status')).toHaveTextContent('Settings saved.');
    expect(modeSelect).toHaveValue('en-only');
    expect(screen.getByRole('button', { name: 'Refresh' })).toBeEnabled();

    resolveStaleRefresh(
      jsonResponse({
        settings: {
          preferLossless: 'false',
          transcodeWavToFlac: 'false',
          defaultLrcMode: 'bilingual',
        },
      }),
    );

    await waitFor(() => {
      expect(screen.getByLabelText('Default LRC Mode')).toHaveValue('en-only');
      expect(screen.getByRole('switch', { name: 'Prefer lossless releases' })).toHaveAttribute(
        'aria-checked',
        'true',
      );
      expect(screen.getByRole('switch', { name: 'Transcode WAV to FLAC' })).toHaveAttribute(
        'aria-checked',
        'true',
      );
    });
  });
});
