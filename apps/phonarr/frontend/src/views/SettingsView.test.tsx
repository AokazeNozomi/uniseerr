import { render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { jsonResponse } from '../test/http_fixtures';
import { SettingsView } from './SettingsView';

describe('SettingsView', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
  });

  it('shows env-configured endpoints and paths as read-only and only persists runtime settings', async () => {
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

    render(<SettingsView />);

    expect(await screen.findByText('PROWLARR_URL')).toBeInTheDocument();
    expect(screen.getByText('SABNZBD_URL')).toBeInTheDocument();
    expect(screen.getByText('QBITTORRENT_URL')).toBeInTheDocument();
    expect(screen.getByText('JELLYFIN_URL')).toBeInTheDocument();
    expect(screen.getByText('KEIGOSUB_URL')).toBeInTheDocument();
    expect(screen.getByText('WEBHOOK_URL')).toBeInTheDocument();
    expect(screen.getByText('ASMR_DIR')).toBeInTheDocument();
    expect(screen.getByText('DOUJINSHI_DIR')).toBeInTheDocument();

    // No editable text or URL inputs for env-configured endpoints/paths
    expect(screen.queryAllByRole('textbox')).toHaveLength(0);

    await user.click(screen.getByLabelText('Prefer lossless releases'));
    await user.click(screen.getByLabelText('Transcode WAV to FLAC'));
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
    expect(await screen.findByText('Settings saved.')).toBeInTheDocument();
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

    render(<SettingsView />);

    const transcodeCheckbox = await screen.findByLabelText('Transcode WAV to FLAC');
    expect(transcodeCheckbox).toBeChecked();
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

    render(<SettingsView />);
    const modeSelect = await screen.findByLabelText('Default LRC Mode');
    expect(modeSelect).toHaveValue('bilingual');

    await user.click(screen.getByRole('button', { name: 'Refresh' }));
    await user.selectOptions(modeSelect, 'en-only');
    await user.click(screen.getByRole('button', { name: 'Save Settings' }));

    expect(await screen.findByText('Settings saved.')).toBeInTheDocument();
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
      expect(screen.getByLabelText('Prefer lossless releases')).toBeChecked();
      expect(screen.getByLabelText('Transcode WAV to FLAC')).toBeChecked();
    });
  });
});
