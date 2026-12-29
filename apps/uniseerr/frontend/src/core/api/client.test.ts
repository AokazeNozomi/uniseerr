import { afterEach, describe, expect, it, vi } from 'vitest';
import { ApiError, apiFetch } from './client';

describe('apiFetch', () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  it.each(['POST', 'PUT', 'PATCH'] as const)(
    'sends Content-Type application/json and empty object body on %s without body',
    async (method) => {
      const fetchMock = vi.spyOn(globalThis, 'fetch').mockResolvedValue(
        new Response(JSON.stringify({ ok: true }), {
          status: 200,
          headers: { 'Content-Type': 'application/json' },
        }),
      );

      await apiFetch('/api/v1/requests/1/approve', { method });

      expect(fetchMock).toHaveBeenCalledTimes(1);
      const [, init] = fetchMock.mock.calls[0]!;
      expect(init?.method).toBe(method);
      expect(init?.body).toBe('{}');
      expect(new Headers(init?.headers).get('Content-Type')).toBe('application/json');
    },
  );

  it('preserves explicit JSON body on POST', async () => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockResolvedValue(
      new Response(JSON.stringify({ id: 'req-1' }), { status: 201 }),
    );

    await apiFetch('/api/v1/requests', {
      method: 'POST',
      body: JSON.stringify({ title: 'Example' }),
    });

    const [, init] = fetchMock.mock.calls[0]!;
    expect(init?.body).toBe(JSON.stringify({ title: 'Example' }));
    expect(new Headers(init?.headers).get('Content-Type')).toBe('application/json');
  });

  it('parses structured { error: { code, message } } responses into ApiError', async () => {
    vi.spyOn(globalThis, 'fetch').mockResolvedValue(
      new Response(
        JSON.stringify({
          error: { code: 'adult_policy_denied', message: 'Adult content is disabled.' },
        }),
        { status: 403 },
      ),
    );

    await expect(apiFetch('/api/v1/discover')).rejects.toMatchObject({
      name: 'ApiError',
      status: 403,
      code: 'adult_policy_denied',
      message: 'Adult content is disabled.',
    } satisfies Partial<ApiError>);
  });

  it('dispatches uniseerr:unauthorized on 401 for non-auth routes', async () => {
    const listener = vi.fn();
    window.addEventListener('uniseerr:unauthorized', listener);
    vi.spyOn(globalThis, 'fetch').mockResolvedValue(
      new Response(JSON.stringify({ error: { code: 'unauthorized', message: 'Sign in required' } }), {
        status: 401,
      }),
    );

    await expect(apiFetch('/api/v1/requests')).rejects.toBeInstanceOf(ApiError);
    expect(listener).toHaveBeenCalledTimes(1);
    window.removeEventListener('uniseerr:unauthorized', listener);
  });
});
