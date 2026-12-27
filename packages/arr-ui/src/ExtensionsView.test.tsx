import { fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { buildCommonIntegrations, createArrBaseApi } from './api';
import { ArrExtensionsView, type ArrExtensionBundle, type ArrExtensionRepo, type ArrExtensionsApi } from './ExtensionsView';

afterEach(() => {
  vi.restoreAllMocks();
});

function createMockExtensionsApi(overrides: Partial<ArrExtensionsApi> = {}): ArrExtensionsApi {
  return {
    getExtensionRepos: vi.fn().mockResolvedValue([]),
    addExtensionRepo: vi.fn(),
    deleteExtensionRepo: vi.fn().mockResolvedValue(undefined),
    syncExtensionRepo: vi.fn().mockResolvedValue([]),
    getExtensions: vi.fn().mockResolvedValue([]),
    installExtension: vi.fn(),
    approveExtension: vi.fn(),
    disableExtension: vi.fn(),
    updateExtensionSettings: vi.fn(),
    ...overrides,
  };
}

describe('ArrExtensionsView', () => {
  it('hides Allowed Hosts and JP Proxy when omitted by backend (Inkarr case)', async () => {
    const repo: ArrExtensionRepo = {
      id: 'repo-1',
      name: 'Community Repo',
      indexUrl: 'https://example.org/index.json',
      ecosystem: 'aidoku',
      enabled: true,
    };
    const bundle: ArrExtensionBundle = {
      id: 'ext-1',
      repoId: 'repo-1',
      name: 'Aidoku Source',
      version: '1.0.0',
      ecosystem: 'aidoku',
      sha256: 'abcdef1234567890abcdef1234567890',
      trustStatus: 'pending_approval',
      bundleUrl: 'https://example.org/ext.aix',
      installed: true,
      enabled: false,
      capabilities: [],
      settings: {},
    };
    const api = createMockExtensionsApi({
      getExtensionRepos: vi.fn().mockResolvedValue([repo]),
      getExtensions: vi.fn().mockResolvedValue([bundle]),
    });

    render(
      <ArrExtensionsView
        api={api}
        runnerName="inkarr-runner"
        trustGateName="UnisourceTrustGate"
        ecosystems={['aidoku', 'paperback']}
      />,
    );

    expect(await screen.findByText('Aidoku Source')).toBeInTheDocument();
    expect(screen.getByLabelText('Repository ecosystem')).toBeInTheDocument();
    expect(screen.queryByText(/JP Proxy/i)).not.toBeInTheDocument();
    expect(screen.queryByText(/allowed host/i)).not.toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: 'Review Trust Gate' }));
    const dialog = screen.getByRole('dialog');
    expect(within(dialog).getByText('UnisourceTrustGate — Aidoku Source')).toBeInTheDocument();
    expect(within(dialog).queryByText(/Allowed Hosts/i)).not.toBeInTheDocument();
    expect(within(dialog).queryByText(/No external hosts declared/i)).not.toBeInTheDocument();
    expect(within(dialog).queryByText(/JP Proxy Policy/i)).not.toBeInTheDocument();
  });

  it('shows Allowed Hosts and JP Proxy when provided by backend (Phonarr case)', async () => {
    const bundle: ArrExtensionBundle = {
      id: 'ext-px',
      repoId: 'repo-px',
      name: 'Sample PX',
      version: '2.1.0',
      sha256: '1234567890abcdef1234567890abcdef',
      allowedHosts: ['api.example.org'],
      jpProxyPolicy: 'fallback_403_451',
      trustStatus: 'pending_approval',
      bundleUrl: 'https://example.org/sample.px',
      installed: true,
      enabled: false,
      capabilities: [],
      settings: {},
    };
    const api = createMockExtensionsApi({
      getExtensions: vi.fn().mockResolvedValue([bundle]),
    });

    render(
      <ArrExtensionsView
        api={api}
        runnerName="phonarr-runner"
        trustGateName="TrustGate"
      />,
    );

    expect(await screen.findByText('Sample PX')).toBeInTheDocument();
    expect(screen.queryByLabelText('Repository ecosystem')).not.toBeInTheDocument();
    expect(screen.getByText('1 allowed host')).toBeInTheDocument();
    expect(screen.getByText('JP Proxy: fallback_403_451')).toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: 'Review Trust Gate' }));
    const dialog = screen.getByRole('dialog');
    expect(within(dialog).getByText('Allowed Hosts (egress allowlist)')).toBeInTheDocument();
    expect(within(dialog).getByText('api.example.org')).toBeInTheDocument();
    expect(within(dialog).getByText('JP Proxy Policy')).toBeInTheDocument();
    expect(within(dialog).getByText('fallback_403_451')).toBeInTheDocument();
  });

  it('keeps ExtensionSettingsModal save errors inside the modal without duplicating a page banner', async () => {
    const bundle: ArrExtensionBundle = {
      id: 'ext-1',
      repoId: 'repo-1',
      name: 'Sample Ext',
      version: '1.0.0',
      sha256: 'abcdef1234567890',
      trustStatus: 'approved',
      bundleUrl: 'https://example.org/sample.px',
      installed: true,
      enabled: true,
      capabilities: [],
      settings: { region: 'jp' },
    };
    const api = createMockExtensionsApi({
      getExtensions: vi.fn().mockResolvedValue([bundle]),
      updateExtensionSettings: vi.fn().mockRejectedValue(new Error('Validation rejected')),
    });

    render(
      <ArrExtensionsView api={api} runnerName="phonarr-runner" trustGateName="TrustGate" />,
    );

    fireEvent.click(await screen.findByRole('button', { name: 'Settings for Sample Ext' }));
    const dialog = screen.getByRole('dialog');
    fireEvent.change(within(dialog).getByLabelText('region'), { target: { value: 'us' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save Settings' }));

    await waitFor(() =>
      expect(within(dialog).getByRole('alert')).toHaveTextContent('Failed to save extension settings.'),
    );
    expect(screen.getAllByRole('alert')).toHaveLength(1);

    fireEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));
    expect(screen.queryByRole('alert')).not.toBeInTheDocument();
  });

  it('preserves modal error and draft input when saving settings on a bundle with undefined settings', async () => {
    const bundle: ArrExtensionBundle = {
      id: 'ext-undef',
      repoId: 'repo-1',
      name: 'No Settings Ext',
      version: '1.0.0',
      sha256: 'abcdef1234567890',
      trustStatus: 'approved',
      bundleUrl: 'https://example.org/sample.px',
      installed: true,
      enabled: true,
      capabilities: [],
      settings: undefined,
    };
    const api = createMockExtensionsApi({
      getExtensions: vi.fn().mockResolvedValue([bundle]),
      updateExtensionSettings: vi.fn().mockRejectedValue(new Error('Validation rejected')),
    });

    render(
      <ArrExtensionsView api={api} runnerName="phonarr-runner" trustGateName="TrustGate" />,
    );

    fireEvent.click(await screen.findByRole('button', { name: 'Settings for No Settings Ext' }));
    const dialog = screen.getByRole('dialog');
    fireEvent.change(within(dialog).getByLabelText('New setting key'), {
      target: { value: 'region' },
    });
    fireEvent.change(within(dialog).getByLabelText('New setting value'), {
      target: { value: 'jp' },
    });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save Settings' }));

    await waitFor(() =>
      expect(within(dialog).getByRole('alert')).toHaveTextContent(
        'Failed to save extension settings.',
      ),
    );
    expect(within(dialog).getByLabelText('New setting key')).toHaveValue('region');
    expect(within(dialog).getByLabelText('New setting value')).toHaveValue('jp');
  });

  it('keeps the Install button available after disabling an uninstalled extension', async () => {
    const bundle: ArrExtensionBundle = {
      id: 'ext-uninstalled',
      repoId: 'repo-1',
      name: 'Pending Uninstalled',
      version: '1.0.0',
      sha256: 'abcdef1234567890',
      trustStatus: 'pending_approval',
      bundleUrl: 'https://example.org/uninstalled.px',
      installed: false,
      enabled: false,
      capabilities: [],
    };
    const disabledBundle: ArrExtensionBundle = {
      ...bundle,
      trustStatus: 'disabled',
    };
    const api = createMockExtensionsApi({
      getExtensions: vi.fn().mockResolvedValue([bundle]),
      disableExtension: vi.fn().mockResolvedValue(disabledBundle),
      installExtension: vi.fn().mockResolvedValue(bundle),
    });

    render(
      <ArrExtensionsView api={api} runnerName="phonarr-runner" trustGateName="TrustGate" />,
    );

    expect(await screen.findByText('Pending Uninstalled')).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Install' })).toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: 'Review Trust Gate' }));
    const dialog = screen.getByRole('dialog');
    fireEvent.click(within(dialog).getByRole('button', { name: 'Disable' }));

    expect(await screen.findByText('Disabled "Pending Uninstalled".')).toBeInTheDocument();
    const installButton = screen.getByRole('button', { name: 'Install' });
    expect(installButton).toBeInTheDocument();

    fireEvent.click(installButton);
    await waitFor(() => expect(api.installExtension).toHaveBeenCalledWith('ext-uninstalled'));
  });

  it('preserves still-persisted extensions from the same repo when sync returns a subset', async () => {
    const repo: ArrExtensionRepo = {
      id: 'repo-1',
      name: 'Main Repo',
      indexUrl: 'https://example.org/index.json',
      enabled: true,
    };
    const existingA: ArrExtensionBundle = {
      id: 'ext-a',
      repoId: 'repo-1',
      name: 'Persisted Source',
      version: '1.0.0',
      sha256: 'aaaa1111bbbb2222',
      trustStatus: 'approved',
      bundleUrl: 'https://example.org/a.px',
      installed: true,
      enabled: true,
      capabilities: [],
    };
    const updatedB: ArrExtensionBundle = {
      id: 'ext-b',
      repoId: 'repo-1',
      name: 'Synced Source',
      version: '2.0.0',
      sha256: 'cccc3333dddd4444',
      trustStatus: 'pending_approval',
      bundleUrl: 'https://example.org/b.px',
      installed: false,
      enabled: false,
      capabilities: [],
    };
    const api = createMockExtensionsApi({
      getExtensionRepos: vi.fn().mockResolvedValue([repo]),
      getExtensions: vi.fn().mockResolvedValue([existingA]),
      syncExtensionRepo: vi.fn().mockResolvedValue([updatedB]),
    });

    render(
      <ArrExtensionsView api={api} runnerName="phonarr-runner" trustGateName="TrustGate" />,
    );

    expect(await screen.findByText('Persisted Source')).toBeInTheDocument();
    fireEvent.click(screen.getByRole('button', { name: 'Sync repository Main Repo' }));

    expect(await screen.findByText('Synced Source')).toBeInTheDocument();
    expect(screen.getByText('Persisted Source')).toBeInTheDocument();
  });
});

describe('createArrBaseApi', () => {
  it('omits allowedHosts and jpProxyPolicy when absent in raw JSON and omits progress when absent', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/extensions') {
        return new Response(
          JSON.stringify({
            items: [
              {
                id: 'ext-1',
                repoId: 'repo-1',
                name: 'Minimal Ext',
                version: '1.0.0',
                downloadUrl: 'https://example.org/ext.aix',
                sha256: 'abc123',
                status: 'approved',
                installed: true,
              },
            ],
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }
      if (url === '/api/v1/queue') {
        return new Response(
          JSON.stringify({
            items: [{ id: 1, jobType: 'download', status: 'queued' }],
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    const baseApi = createArrBaseApi();
    const [ext] = await baseApi.getExtensions();
    expect(ext.allowedHosts).toBeUndefined();
    expect(ext.jpProxyPolicy).toBeUndefined();
    expect(ext.ecosystem).toBeUndefined();

    const [job] = await baseApi.getQueue();
    expect('progress' in job).toBe(false);
  });

  it('builds common integrations from summary', () => {
    const integrations = buildCommonIntegrations({
      runnerUrl: 'http://runner:8080',
      runnerTokenConfigured: false,
      prowlarrUrl: 'http://prowlarr:9696',
      prowlarrApiKeyConfigured: true,
    });
    const runner = integrations.find((item) => item.id === 'runner');
    const prowlarr = integrations.find((item) => item.id === 'prowlarr');
    expect(runner).toMatchObject({ configured: true, enabled: false, note: 'RUNNER_TOKEN missing' });
    expect(prowlarr).toMatchObject({ configured: true, enabled: true, note: null });
  });
});
