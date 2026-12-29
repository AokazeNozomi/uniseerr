export class ApiError extends Error {
  readonly status: number;
  readonly code: string;

  constructor(message: string, status: number, code = 'http_error') {
    super(message);
    this.name = 'ApiError';
    this.status = status;
    this.code = code;
  }
}

export interface ApiRequestResult {
  ok: boolean;
  status: number;
  payload: unknown;
}

const MUTATING_METHODS = new Set(['POST', 'PUT', 'PATCH']);

function parseApiError(payload: unknown, status: number): { code: string; message: string } {
  if (typeof payload === 'object' && payload !== null && 'error' in payload) {
    const errorObject = (payload as { error: unknown }).error;
    if (typeof errorObject === 'object' && errorObject !== null) {
      const rawCode = (errorObject as { code?: unknown }).code;
      const rawMessage = (errorObject as { message?: unknown }).message;
      return {
        code: typeof rawCode === 'string' && rawCode.length > 0 ? rawCode : 'api_error',
        message:
          typeof rawMessage === 'string' && rawMessage.length > 0
            ? rawMessage
            : `Request failed (HTTP ${status})`,
      };
    }
  }
  return {
    code: 'http_error',
    message: `Request failed (HTTP ${status})`,
  };
}

export function throwApiError(payload: unknown, status: number): never {
  const parsed = parseApiError(payload, status);
  throw new ApiError(parsed.message, status, parsed.code);
}

export async function apiRequest(path: string, init: RequestInit = {}): Promise<ApiRequestResult> {
  const method = (init.method ?? 'GET').toUpperCase();
  const isMutating = MUTATING_METHODS.has(method);
  const headers = new Headers(init.headers);

  if (isMutating && !headers.has('Content-Type')) {
    headers.set('Content-Type', 'application/json');
  }

  const body = isMutating ? (init.body ?? '{}') : init.body;

  const response = await fetch(path, {
    credentials: 'same-origin',
    ...init,
    method,
    headers,
    body,
  });

  if (response.status === 204) {
    return { ok: true, status: 204, payload: undefined };
  }

  const text = await response.text();
  let payload: unknown = {};
  if (text.length > 0) {
    try {
      payload = JSON.parse(text);
    } catch {
      payload = {};
    }
  }

  if (response.status === 401 && !path.startsWith('/api/v1/auth/')) {
    window.dispatchEvent(new CustomEvent('uniseerr:unauthorized'));
  }

  return { ok: response.ok, status: response.status, payload };
}

export async function apiFetch<T>(path: string, init: RequestInit = {}): Promise<T> {
  const result = await apiRequest(path, init);
  if (!result.ok) {
    throwApiError(result.payload, result.status);
  }
  return result.payload as T;
}
