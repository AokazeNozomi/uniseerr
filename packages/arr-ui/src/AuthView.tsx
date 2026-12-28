import { useEffect, useState, type ComponentType, type FormEvent } from 'react';
import { Lock, ShieldCheck } from 'lucide-react';
import { ErrorBanner, type AccentTheme } from './ui';

export interface ArrAuthStatusLike {
  initialized: boolean;
  authenticated: boolean;
  username?: string | null;
}

export function ArrAuthView<TStatus extends ArrAuthStatusLike>({
  appName,
  libraryNoun,
  AppIcon,
  accent = 'emerald',
  mode,
  onSubmitSetup,
  onSubmitLogin,
  onAuthenticated,
  formatError,
}: {
  appName: string;
  libraryNoun: string;
  AppIcon: ComponentType<{ className?: string }>;
  accent?: AccentTheme;
  mode: 'setup' | 'login';
  onSubmitSetup: (credentials: { username: string; password: string }) => Promise<TStatus>;
  onSubmitLogin: (credentials: { username: string; password: string }) => Promise<TStatus>;
  onAuthenticated: (status: TStatus) => void;
  formatError: (caught: unknown) => string;
}) {
  const [username, setUsername] = useState(mode === 'setup' ? 'admin' : '');
  const [password, setPassword] = useState('');
  const [confirmPassword, setConfirmPassword] = useState('');
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    setUsername(mode === 'setup' ? 'admin' : '');
    setPassword('');
    setConfirmPassword('');
    setError(null);
  }, [mode]);

  const isSetup = mode === 'setup';

  async function handleSubmit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    setError(null);

    const trimmedUsername = username.trim();
    if (!trimmedUsername) {
      setError('Username is required.');
      return;
    }
    if (isSetup && password.length < 10) {
      setError('Password must be at least 10 characters.');
      return;
    }
    if (isSetup && password !== confirmPassword) {
      setError('Passwords do not match.');
      return;
    }

    setSubmitting(true);
    try {
      const nextStatus = isSetup
        ? await onSubmitSetup({ username: trimmedUsername, password })
        : await onSubmitLogin({ username: trimmedUsername, password });
      onAuthenticated({
        ...nextStatus,
        initialized: true,
        authenticated: true,
        username: nextStatus.username ?? trimmedUsername,
      });
    } catch (caught) {
      setError(formatError(caught));
    } finally {
      setSubmitting(false);
    }
  }

  return (
    <div
      data-accent={accent}
      className="flex min-h-screen items-center justify-center bg-[#0B0D14] px-4 py-12"
    >
      <div className="w-full max-w-md rounded-2xl border border-[#1F2638] bg-[#111520] p-7 shadow-2xl">
        <div className="mb-6 flex items-center gap-3">
          <div className="flex h-11 w-11 items-center justify-center rounded-xl bg-[var(--arr-accent-soft)] text-[var(--arr-accent-text)] ring-1 ring-[var(--arr-accent-ring)]">
            <AppIcon className="h-6 w-6" />
          </div>
          <div>
            <h1 className="text-xl font-semibold text-white">{appName}</h1>
            <p className="text-xs text-slate-400">
              {isSetup ? 'Initial administrator setup' : `Sign in to manage your ${libraryNoun} library`}
            </p>
          </div>
        </div>

        <div className="mb-5 flex items-center gap-2 rounded-lg border border-[var(--arr-accent-border)] bg-[var(--arr-accent-soft)] px-3 py-2 text-xs text-[var(--arr-accent-text)]">
          {isSetup ? <ShieldCheck className="h-4 w-4 shrink-0" /> : <Lock className="h-4 w-4 shrink-0" />}
          <span>
            {isSetup
              ? `Create the local admin account to unlock ${appName} and protect API access.`
              : 'Enter your administrator credentials to continue.'}
          </span>
        </div>

        {error ? (
          <div className="mb-4">
            <ErrorBanner message={error} />
          </div>
        ) : null}

        <form onSubmit={handleSubmit} className="space-y-4">
          <div>
            <label htmlFor="auth-username" className="mb-1.5 block text-sm font-medium text-slate-300">
              Username
            </label>
            <input
              id="auth-username"
              type="text"
              autoComplete="username"
              required
              value={username}
              onChange={(event) => setUsername(event.target.value)}
              className="w-full rounded-lg border border-[#263049] bg-[#0B0D14] px-3.5 py-2.5 text-sm text-white placeholder-slate-500 focus:border-[var(--arr-accent-border)] focus:outline-none focus:ring-1 focus:ring-[var(--arr-accent-ring)]"
              placeholder="admin"
            />
          </div>

          <div>
            <label htmlFor="auth-password" className="mb-1.5 block text-sm font-medium text-slate-300">
              Password
            </label>
            <input
              id="auth-password"
              type="password"
              autoComplete={isSetup ? 'new-password' : 'current-password'}
              required
              value={password}
              onChange={(event) => setPassword(event.target.value)}
              className="w-full rounded-lg border border-[#263049] bg-[#0B0D14] px-3.5 py-2.5 text-sm text-white placeholder-slate-500 focus:border-[var(--arr-accent-border)] focus:outline-none focus:ring-1 focus:ring-[var(--arr-accent-ring)]"
              placeholder={isSetup ? 'At least 10 characters' : 'Enter password'}
            />
          </div>

          {isSetup ? (
            <div>
              <label htmlFor="auth-confirm-password" className="mb-1.5 block text-sm font-medium text-slate-300">
                Confirm password
              </label>
              <input
                id="auth-confirm-password"
                type="password"
                autoComplete="new-password"
                required
                value={confirmPassword}
                onChange={(event) => setConfirmPassword(event.target.value)}
                className="w-full rounded-lg border border-[#263049] bg-[#0B0D14] px-3.5 py-2.5 text-sm text-white placeholder-slate-500 focus:border-[var(--arr-accent-border)] focus:outline-none focus:ring-1 focus:ring-[var(--arr-accent-ring)]"
                placeholder="Re-enter password"
              />
            </div>
          ) : null}

          <button
            type="submit"
            disabled={submitting}
            className="w-full rounded-lg bg-[var(--arr-accent-btn-bg)] px-4 py-2.5 text-sm font-semibold text-[var(--arr-accent-btn-fg)] transition hover:bg-[var(--arr-accent-btn-hover)] disabled:cursor-not-allowed disabled:opacity-60"
          >
            {submitting ? 'Please wait…' : isSetup ? 'Create admin account' : 'Sign in'}
          </button>
        </form>
      </div>
    </div>
  );
}
