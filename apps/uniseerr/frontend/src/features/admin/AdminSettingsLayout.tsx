import { BookOpen, ExternalLink } from 'lucide-react';
import { NavLink, Outlet, useLocation } from 'react-router-dom';

const SETTINGS_TABS = [
  { to: '/settings/general', label: 'General & Webhooks' },
  { to: '/settings/instances', label: 'Service Instances' },
  { to: '/settings/users', label: 'Users & Quotas' },
  { to: '/settings/overrides', label: 'Override Rules' },
  { to: '/settings/blocklist', label: 'Blocklist' },
] as const;

export function AdminSettingsLayout() {
  const location = useLocation();

  return (
    <div className="space-y-6">
      <div className="flex flex-wrap items-center justify-between gap-4">
        <h1 className="text-2xl font-bold tracking-tight text-white">Settings</h1>

        <div className="flex flex-wrap gap-2">
          <a
            href="/api-docs"
            target="_blank"
            rel="noreferrer noopener"
            className="inline-flex items-center gap-1.5 rounded-xl border border-sky-500/40 bg-sky-500/15 px-3.5 py-2 text-xs font-semibold text-sky-200 transition hover:bg-sky-500/25"
          >
            <BookOpen className="h-3.5 w-3.5" aria-hidden="true" />
            API Docs
          </a>
          <a
            href="https://aokazenozomi.github.io/uniseerr/"
            target="_blank"
            rel="noreferrer noopener"
            className="inline-flex items-center gap-1.5 rounded-xl border border-slate-700 bg-[#141c2f] px-3.5 py-2 text-xs font-semibold text-slate-200 transition hover:bg-slate-800"
          >
            <ExternalLink className="h-3.5 w-3.5" aria-hidden="true" />
            Documentation
          </a>
        </div>
      </div>

      <nav
        aria-label="Settings sections"
        className="flex flex-wrap gap-2 border-b border-slate-800 pb-3"
      >
        {SETTINGS_TABS.map((tab) => {
          const isActive = location.pathname === tab.to;
          return (
            <NavLink
              key={tab.to}
              to={tab.to}
              aria-current={isActive ? 'page' : undefined}
              className={`rounded-xl px-4 py-2 text-sm font-medium transition ${
                isActive
                  ? 'bg-sky-600 text-white'
                  : 'text-slate-400 hover:bg-slate-800 hover:text-white'
              }`}
            >
              {tab.label}
            </NavLink>
          );
        })}
      </nav>

      <Outlet />
    </div>
  );
}
