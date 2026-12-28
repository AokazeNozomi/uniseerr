import { beforeEach, describe, expect, it, vi } from 'vitest';
import { api, ApiError } from './client';
import { jsonResponse } from '../test/http_fixtures';

describe('api client mutating request headers and error parsing', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
  });

  it('sends Content-Type: application/json and empty JSON body on empty-body POST calls', async () => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/auth/logout') {
        return jsonResponse({ authenticated: false });
      }
      if (url === '/api/v1/library/scan') {
        return jsonResponse({ ok: true, message: 'Scan started.' });
      }
      if (url === '/api/v1/library/work-1/actions/hydrate') {
        return jsonResponse({ ok: true, message: 'Hydrated.', data: { hydrationStatus: 'hydrated' } });
      }
      if (url === '/api/v1/library/work-1/actions/reinject_comicinfo') {
        return jsonResponse({ ok: true, message: 'ComicInfo updated.' });
      }
      if (url === '/api/v1/extensions/ext-1/disable') {
        return jsonResponse({
          id: 'ext-1',
          repoId: 'repo-1',
          name: 'Sample Extension',
          version: '1.0.0',
          ecosystem: 'aidoku',
          downloadUrl: 'https://example.org/ext.aix',
          sha256: 'a'.repeat(64),
          status: 'disabled',
          languages: ['en'],
          contentRating: 'safe',
          settings: {},
          installed: true,
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    await api.logout();
    await api.scanLibrary();
    await api.hydrateLibraryWork('work-1');
    await api.reinjectComicInfo('work-1');
    const disabled = await api.disableExtension('ext-1');

    expect(disabled.allowedHosts).toBeUndefined();
    expect(disabled.jpProxyPolicy).toBeUndefined();

    expect(fetchMock).toHaveBeenCalledTimes(5);

    for (const [url, init] of fetchMock.mock.calls) {
      expect(typeof url).toBe('string');
      expect(init?.method).toBe('POST');
      expect(init?.body).toBe('{}');
      const headers = new Headers(init?.headers);
      expect(headers.get('Content-Type')).toBe('application/json');
    }
  });

  it('parses structured { error: { code, message } } responses into ApiError', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async () => {
      return jsonResponse(
        {
          error: {
            code: 'digest_mismatch',
            message: 'Expected SHA-256 digest does not match bundle.',
          },
        },
        409,
      );
    });

    await expect(api.approveExtension('ext-1', 'b'.repeat(64))).rejects.toMatchObject({
      name: 'ApiError',
      status: 409,
      code: 'digest_mismatch',
      message: 'Expected SHA-256 digest does not match bundle.',
    });

    try {
      await api.approveExtension('ext-1', 'b'.repeat(64));
    } catch (caught) {
      expect(caught).toBeInstanceOf(ApiError);
    }
  });

  it('paginates api.getLibrary() transparently until a page returns fewer than 50 items', async () => {
    const requestedUrls: string[] = [];
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      requestedUrls.push(url);
      if (url === '/api/v1/library?page=1&limit=50') {
        return jsonResponse({
          items: Array.from({ length: 50 }, (_, index) => ({
            externalId: `work-${index + 1}`,
            providerId: 'local',
            title: `Work ${index + 1}`,
            capabilitiesState: {
              chapterCount: 1,
              pageCount: 10,
              relativePath: `Manga/Work ${index + 1}`,
            },
          })),
        });
      }
      if (url === '/api/v1/library?page=2&limit=50') {
        return jsonResponse({
          items: Array.from({ length: 3 }, (_, index) => ({
            externalId: `work-${index + 51}`,
            providerId: 'local',
            title: `Work ${index + 51}`,
            capabilitiesState: { chapterCount: 2, pageCount: 20 },
          })),
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    const works = await api.getLibrary();
    expect(requestedUrls).toEqual([
      '/api/v1/library?page=1&limit=50',
      '/api/v1/library?page=2&limit=50',
    ]);
    expect(works).toHaveLength(53);
    expect(works[0].id).toBe('work-1');
    expect(works[0].relativePath).toBe('Manga/Work 1');
    expect(works[52].id).toBe('work-53');
  });

  it('deduplicates api.getLibrary() items across pages, stops on repeated page, caps at 200 pages, and forwards AbortSignal', async () => {
    // 1. Repeated full page stops on page 2 without infinite loop.
    const repeatedUrls: string[] = [];
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      repeatedUrls.push(url);
      return jsonResponse({
        items: Array.from({ length: 50 }, (_, index) => ({
          externalId: `dup-${index + 1}`,
          providerId: 'local',
          title: `Dup ${index + 1}`,
        })),
      });
    });

    const repeatedWorks = await api.getLibrary();
    expect(repeatedUrls).toEqual([
      '/api/v1/library?page=1&limit=50',
      '/api/v1/library?page=2&limit=50',
    ]);
    expect(repeatedWorks).toHaveLength(50);

    // 2. Partial overlap deduplicates while preserving distinct providerId:externalId keys.
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/library?page=1&limit=50') {
        return jsonResponse({
          items: Array.from({ length: 50 }, (_, index) => ({
            externalId: `shared-${index + 1}`,
            providerId: 'provider-a',
            title: `A ${index + 1}`,
          })),
        });
      }
      return jsonResponse({
        items: [
          { externalId: 'shared-50', providerId: 'provider-a', title: 'A 50 duplicate' },
          { externalId: 'shared-50', providerId: 'provider-b', title: 'B 50 distinct' },
        ],
      });
    });

    const overlapWorks = await api.getLibrary();
    expect(overlapWorks).toHaveLength(51);

    // 3. Caps pagination at MAX_LIBRARY_PAGES (200) even when every page returns unique items.
    let pageCalls = 0;
    vi.spyOn(globalThis, 'fetch').mockImplementation(async () => {
      pageCalls += 1;
      const current = pageCalls;
      return jsonResponse({
        items: Array.from({ length: 50 }, (_, index) => ({
          externalId: `p${current}-item-${index + 1}`,
          providerId: 'local',
          title: `Page ${current} Item ${index + 1}`,
        })),
      });
    });

    const cappedWorks = await api.getLibrary();
    expect(pageCalls).toBe(200);
    expect(cappedWorks).toHaveLength(10_000);

    // 4. Forwards AbortSignal and surfaces AbortError.
    const controller = new AbortController();
    const abortFetch = vi.spyOn(globalThis, 'fetch').mockImplementation(async (_input, init) => {
      expect(init?.signal).toBe(controller.signal);
      controller.abort();
      throw new DOMException('Aborted', 'AbortError');
    });

    await expect(api.getLibrary(controller.signal)).rejects.toMatchObject({
      name: 'AbortError',
    });
    expect(abortFetch).toHaveBeenCalledTimes(1);
  });
});
