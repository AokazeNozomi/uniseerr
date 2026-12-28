export class ApiError extends Error {
  readonly status: number;
  readonly code?: string;

  constructor(status: number, message: string, code?: string) {
    super(message);
    this.name = 'ApiError';
    this.status = status;
    this.code = code;
  }
}

const ASCII_CONTROL_CHARACTER_REGEX = /[\u0000-\u001f\u007f]/;

export function isSafeHttpOrRelativeUrl(raw: string | null | undefined): raw is string {
  if (!raw) return false;
  if (ASCII_CONTROL_CHARACTER_REGEX.test(raw)) return false;
  const trimmed = raw.trim();
  if (!trimmed) return false;
  if (trimmed.startsWith('/') && !trimmed.startsWith('//') && !trimmed.startsWith('/\\')) {
    try {
      return new URL(trimmed, 'https://relative.invalid').origin === 'https://relative.invalid';
    } catch {
      return false;
    }
  }
  try {
    const parsed = new URL(trimmed);
    return parsed.protocol === 'https:' || parsed.protocol === 'http:';
  } catch {
    return false;
  }
}

export function formatBytes(bytes: number): string {
  if (!Number.isFinite(bytes) || bytes <= 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  const exponent = Math.min(Math.floor(Math.log(bytes) / Math.log(1024)), units.length - 1);
  const value = bytes / 1024 ** exponent;
  return `${value >= 10 || exponent === 0 ? value.toFixed(0) : value.toFixed(1)} ${units[exponent]}`;
}

export function formatShortSha(sha256: string): string {
  if (sha256.length <= 16) return sha256;
  return `${sha256.slice(0, 10)}…${sha256.slice(-6)}`;
}

export function normalizeVersion(version: string): string {
  return version.trim().replace(/^v(?=\d)/i, '');
}

export function parseBooleanSetting(raw: string | undefined, fallback: boolean): boolean {
  if (raw === undefined) return fallback;
  const normalized = raw.trim().toLowerCase();
  if (normalized === 'true' || normalized === '1') return true;
  if (normalized === 'false' || normalized === '0') return false;
  return fallback;
}

export async function requestJson<T>(path: string, init: RequestInit = {}): Promise<T> {
  const method = (init.method ?? 'GET').toUpperCase();
  const isMutatingJson = method === 'POST' || method === 'PUT' || method === 'PATCH';
  const headers = new Headers(init.headers);
  headers.set('Accept', 'application/json');
  if (isMutatingJson || (init.body !== undefined && !headers.has('Content-Type'))) {
    headers.set('Content-Type', 'application/json');
  }

  const response = await fetch(path, {
    credentials: 'same-origin',
    ...init,
    ...(isMutatingJson ? { body: init.body ?? '{}' } : {}),
    headers,
  });

  if (!response.ok) {
    let message = `Request failed (${response.status})`;
    let code: string | undefined;
    const rawText = await response.text().catch(() => '');
    if (rawText.trim()) {
      try {
        const data = JSON.parse(rawText) as {
          error?: string | { code?: string; message?: string };
          message?: string;
          detail?: string;
        };
        if (typeof data.error === 'string') {
          message = data.error;
        } else if (data.error && typeof data.error === 'object') {
          if (typeof data.error.code === 'string') {
            code = data.error.code;
          }
          if (typeof data.error.message === 'string') {
            message = data.error.message;
          }
        } else {
          message = data.message ?? data.detail ?? message;
        }
      } catch {
        message = rawText.trim();
      }
    }
    throw new ApiError(response.status, message, code);
  }

  if (response.status === 204) {
    return undefined as T;
  }
  const rawBody = await response.text();
  if (!rawBody.trim()) {
    return undefined as T;
  }
  return JSON.parse(rawBody) as T;
}
