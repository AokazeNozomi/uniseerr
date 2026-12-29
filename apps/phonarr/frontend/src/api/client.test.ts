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

  it('paginates /api/v1/library via shared fetchPaginatedLibrary, deduplicates entries, and forwards AbortSignal', async () => {
    const page1Items = Array.from({ length: 200 }, (_, index) => ({
      externalId: `RJ${String(index + 1).padStart(6, '0')}`,
      providerId: 'prov-1',
      title: `Work ${index + 1}`,
    }));
    const page2Items = [
      { externalId: 'RJ000200', providerId: 'prov-1', title: 'Work 200' },
      { externalId: 'RJ000201', providerId: 'prov-1', title: 'Work 201' },
      { externalId: 'RJ000202', providerId: 'prov-1', title: 'Work 202' },
    ];

    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/library?page=1&limit=200') {
        return jsonResponse({ items: page1Items });
      }
      if (url === '/api/v1/library?page=2&limit=200') {
        return jsonResponse({ items: page2Items });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    const controller = new AbortController();
    const works = await api.getLibrary(controller.signal);

    expect(works).toHaveLength(202);
    expect(works[0]?.id).toBe('RJ000001');
    expect(works[201]?.id).toBe('RJ000202');
    expect(fetchMock).toHaveBeenCalledTimes(2);
    expect(fetchMock.mock.calls[0]?.[1]?.signal).toBe(controller.signal);
    expect(fetchMock.mock.calls[1]?.[1]?.signal).toBe(controller.signal);
  });

  it('does not leak raw baseApi helpers (getSystemSummary, getRawSettings, updateRawSettings)', () => {
    expect('getSystemSummary' in api).toBe(false);
    expect('getRawSettings' in api).toBe(false);
    expect('updateRawSettings' in api).toBe(false);
    expect('getShellQueueSnapshot' in api).toBe(false);
  });
});
