import { ShieldAlert } from 'lucide-react';
import { Link, Outlet } from 'react-router-dom';
import { EmptyState } from '../core/ui/EmptyState';
import { useAuth } from './AuthGate';

export function RequireAdmin() {
  const auth = useAuth();
  if (auth.user?.role !== 'admin') {
    return (
      <EmptyState
        icon={ShieldAlert}
        title="Administrator Access Required"
        description="Only administrators can access this section."
        action={
          <Link
            to="/"
            className="inline-flex items-center rounded-xl bg-sky-600 px-4 py-2 text-sm font-semibold text-white transition hover:bg-sky-500"
          >
            Back to Discover
          </Link>
        }
      />
    );
  }
  return <Outlet />;
}
