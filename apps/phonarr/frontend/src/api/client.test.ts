import { beforeEach, describe, expect, it, vi } from 'vitest';
import { api } from './client';

function jsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json' },
  });
}

describe('api client mutating request headers', () => {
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
    await api.disableExtension('ext-1');

    expect(fetchMock).toHaveBeenCalledTimes(3);

    for (const [url, init] of fetchMock.mock.calls) {
      expect(typeof url).toBe('string');
      expect(init?.method).toBe('POST');
      expect(init?.body).toBe('{}');
      const headers = new Headers(init?.headers);
      expect(headers.get('Content-Type')).toBe('application/json');
    }
  });
});
