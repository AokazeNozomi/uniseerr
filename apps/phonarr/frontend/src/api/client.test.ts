import { beforeEach, describe, expect, it, vi } from 'vitest';
import { jsonResponse } from '../test/http_fixtures';
import { api } from './client';

describe('api client mutating request headers & helpers', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
  });

  it('sends Content-Type: application/json and empty JSON body on empty-body POST calls', async () => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/auth/logout') {
        return jsonResponse({ authenticated: false });
      }
      if (url === '/api/v1/library/work-1/actions/generate_subtitles') {
        return jsonResponse({ ok: true, message: 'Queued', data: { status: 'queued' } });
      }
      if (url === '/api/v1/library/scan') {
        return jsonResponse({ ok: true, scannedWorks: 4 });
      }
      if (url === '/api/v1/extensions/ext-1/disable') {
        return jsonResponse({
          id: 'ext-1',
          repoId: 'repo-1',
          name: 'Sample Extension',
          version: '1.0.0',
          downloadUrl: 'https://example.org/ext.px',
          sha256: 'a'.repeat(64),
          status: 'disabled',
          jpProxyPolicy: 'never',
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    await api.logout();
    await api.generateSubtitles('work-1');
    const scanResult = await api.scanLibrary();
    await api.disableExtension('ext-1');

    expect(scanResult).toEqual({ ok: true, scannedWorks: 4 });
    expect(fetchMock).toHaveBeenCalledTimes(4);

    for (const [url, init] of fetchMock.mock.calls) {
      expect(typeof url).toBe('string');
      expect(init?.method).toBe('POST');
      expect(init?.body).toBe('{}');
      const headers = new Headers(init?.headers);
      expect(headers.get('Content-Type')).toBe('application/json');
    }
  });

  it('computes active queueCount and queuedKeys from non-terminal queue jobs and requests', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/queue') {
        return jsonResponse({
          items: [
            {
              id: 1,
              jobType: 'fulfill_request',
              status: 'running',
              payload: { request: { providerId: 'prov-1', externalId: 'RJ111' } },
            },
            {
              id: 2,
              jobType: 'fulfill_request',
              status: 'completed',
              payload: { request: { providerId: 'prov-1', externalId: 'RJ222' } },
            },
          ],
        });
      }
      if (url === '/api/v1/requests') {
        return jsonResponse({
          items: [
            { remoteRequestId: 'r1', status: 'queued' },
            { remoteRequestId: 'r2', status: 'failed' },
          ],
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    const snapshot = await api.getShellQueueSnapshot();
    expect(snapshot.queueCount).toBe(2);
    expect(snapshot.queuedKeys.has('prov-1:RJ111')).toBe(true);
    expect(snapshot.queuedKeys.has('prov-1:RJ222')).toBe(false);
  });
});
