export type ProxyMode = 'default' | 'proxy' | 'direct';

export function proxyModeFromValue(value: boolean | null | undefined): ProxyMode {
  if (value === true) {
    return 'proxy';
  }
  if (value === false) {
    return 'direct';
  }
  return 'default';
}

export function proxyValueFromMode(mode: ProxyMode): boolean | null {
  if (mode === 'proxy') {
    return true;
  }
  if (mode === 'direct') {
    return false;
  }
  return null;
}

export function ExtensionProxySection({
  extensionId,
  proxyMode,
  showUnconfiguredHint,
  onChange,
}: {
  extensionId: string;
  proxyMode: ProxyMode;
  showUnconfiguredHint: boolean;
  onChange: (nextMode: ProxyMode) => void;
}) {
  return (
    <div className="space-y-1.5">
      <label htmlFor={`ext-proxy-${extensionId}`} className="text-xs font-medium text-slate-200">
        VPN Proxy Routing
      </label>
      <select
        id={`ext-proxy-${extensionId}`}
        value={proxyMode}
        onChange={(event) => onChange(event.target.value as ProxyMode)}
        className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2 text-sm text-white focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
      >
        <option value="default">Default (manifest)</option>
        <option value="proxy">Always via proxy</option>
        <option value="direct">Direct</option>
      </select>
      {showUnconfiguredHint ? (
        <p className="rounded-lg border border-amber-500/40 bg-amber-950/30 px-3 py-2 text-xs text-amber-200">
          This extension recommends routing through a proxy, but <code>JP_PROXY_URL</code> is not
          configured on the server.
        </p>
      ) : null}
    </div>
  );
}
