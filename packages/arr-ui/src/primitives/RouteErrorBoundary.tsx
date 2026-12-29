import { AlertTriangle } from 'lucide-react';
import { Component, type ErrorInfo, type ReactNode } from 'react';

export interface RouteErrorBoundaryProps {
  children: ReactNode;
  resetKey?: unknown;
  onReset?: () => void;
  title?: string;
}

interface RouteErrorBoundaryState {
  hasError: boolean;
  message: string;
}

export class RouteErrorBoundary extends Component<
  RouteErrorBoundaryProps,
  RouteErrorBoundaryState
> {
  state: RouteErrorBoundaryState = { hasError: false, message: '' };

  static getDerivedStateFromError(error: Error): RouteErrorBoundaryState {
    return { hasError: true, message: error.message || 'An unexpected error occurred.' };
  }

  componentDidCatch(error: Error, info: ErrorInfo) {
    console.error('RouteErrorBoundary caught error:', error, info);
  }

  componentDidUpdate(prevProps: RouteErrorBoundaryProps) {
    if (this.state.hasError && !Object.is(prevProps.resetKey, this.props.resetKey)) {
      this.setState({ hasError: false, message: '' });
    }
  }

  private handleReset = () => {
    this.setState({ hasError: false, message: '' });
    this.props.onReset?.();
  };

  render() {
    if (this.state.hasError) {
      return (
        <div
          role="alert"
          className="mx-auto my-12 max-w-lg rounded-2xl border border-rose-500/40 bg-rose-950/30 p-6 text-center"
        >
          <AlertTriangle className="mx-auto h-8 w-8 text-rose-300" aria-hidden="true" />
          <h2 className="mt-3 text-lg font-semibold text-white">
            {this.props.title ?? 'Something went wrong'}
          </h2>
          <p className="mt-1.5 text-sm text-rose-200/90">{this.state.message}</p>
          <div className="mt-5 flex items-center justify-center gap-2.5">
            {this.props.onReset ? (
              <button
                type="button"
                onClick={this.handleReset}
                className="rounded-xl border border-slate-700 bg-slate-900/60 px-4 py-2 text-sm font-medium text-slate-200 transition hover:bg-slate-800 hover:text-white"
              >
                Try Again
              </button>
            ) : null}
            <button
              type="button"
              onClick={() => window.location.reload()}
              className="rounded-xl bg-[var(--arr-accent-btn-bg)] px-4 py-2 text-sm font-medium text-[var(--arr-accent-btn-fg)] transition hover:bg-[var(--arr-accent-btn-hover)]"
            >
              Reload Page
            </button>
          </div>
        </div>
      );
    }
    return this.props.children;
  }
}
