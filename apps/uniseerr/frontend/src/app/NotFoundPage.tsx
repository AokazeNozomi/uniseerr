import { Compass } from 'lucide-react';
import { Link } from 'react-router-dom';
import { EmptyState } from '../core/ui/EmptyState';

export function NotFoundPage() {
  return (
    <div className="py-10">
      <EmptyState
        icon={Compass}
        title="Page not found"
        description="The page you requested does not exist or may have moved."
        action={
          <Link
            to="/"
            className="inline-flex items-center rounded-xl bg-sky-600 px-4 py-2 text-sm font-semibold text-white transition hover:bg-sky-500"
          >
            Back to Discover
          </Link>
        }
      />
    </div>
  );
}
