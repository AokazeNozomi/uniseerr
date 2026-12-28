import { fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { buildCommonIntegrations, createArrBaseApi } from './api';
import { ArrExtensionsView, type ArrExtensionBundle, type ArrExtensionRepo, type ArrExtensionsApi } from './ExtensionsView';
import { ApiError } from './http';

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

  it('reconciles open Trust Gate and Settings modals against synced results', async () => {
    const repo: ArrExtensionRepo = {
      id: 'repo-1',
      name: 'Main Repo',
      indexUrl: 'https://example.org/index.json',
      enabled: true,
    };
    const initial: ArrExtensionBundle = {
      id: 'ext-1',
      repoId: 'repo-1',
      name: 'Sample Ext',
      version: '1.0.0',
      sha256: '1111111111111111',
      trustStatus: 'pending_approval',
      bundleUrl: 'https://example.org/sample.px',
      installed: true,
      enabled: false,
      capabilities: [],
      settings: { region: 'jp' },
    };
    const synced: ArrExtensionBundle = {
      ...initial,
      version: '2.0.0',
      sha256: '2222222222222222',
      trustStatus: 'digest_changed',
      previousSha256: '1111111111111111',
      settings: { region: 'en' },
    };
    const api = createMockExtensionsApi({
      getExtensionRepos: vi.fn().mockResolvedValue([repo]),
      getExtensions: vi.fn().mockResolvedValue([initial]),
      syncExtensionRepo: vi.fn().mockResolvedValue([synced]),
    });

    render(<ArrExtensionsView api={api} runnerName="phonarr-runner" trustGateName="TrustGate" />);

    fireEvent.click(await screen.findByRole('button', { name: 'Review Trust Gate' }));
    const trustDialog = screen.getByRole('dialog');
    expect(within(trustDialog).getByText('1111111111111111')).toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: 'Sync repository Main Repo' }));
    expect(await within(trustDialog).findByText('2222222222222222')).toBeInTheDocument();

    fireEvent.click(within(trustDialog).getByRole('button', { name: 'Close modal' }));
    fireEvent.click(screen.getByRole('button', { name: 'Settings for Sample Ext' }));
    const settingsDialog = screen.getByRole('dialog');
    expect(within(settingsDialog).getByLabelText('region')).toHaveValue('en');
  });

  it('guards modal close/open when async approve, disable, install, or save resolves after switching bundles', async () => {
    let resolveApproveA!: (value: ArrExtensionBundle) => void;
    let resolveInstallA!: (value: ArrExtensionBundle) => void;
    const repo: ArrExtensionRepo = {
      id: 'repo-1',
      name: 'Main Repo',
      indexUrl: 'https://example.org/index.json',
      enabled: true,
    };
    const bundleA: ArrExtensionBundle = {
      id: 'ext-a',
      repoId: 'repo-1',
      name: 'Bundle A',
      version: '1.0.0',
      sha256: 'aaaa1111aaaa1111',
      trustStatus: 'pending_approval',
      bundleUrl: 'https://example.org/a.px',
      installed: true,
      enabled: false,
      capabilities: [],
    };
    const bundleB: ArrExtensionBundle = {
      id: 'ext-b',
      repoId: 'repo-1',
      name: 'Bundle B',
      version: '1.0.0',
      sha256: 'bbbb2222bbbb2222',
      trustStatus: 'pending_approval',
      bundleUrl: 'https://example.org/b.px',
      installed: true,
      enabled: false,
      capabilities: [],
    };
    const bundleC: ArrExtensionBundle = {
      id: 'ext-c',
      repoId: 'repo-1',
      name: 'Bundle C',
      version: '1.0.0',
      sha256: 'cccc3333cccc3333',
      trustStatus: 'pending_approval',
      bundleUrl: 'https://example.org/c.px',
      installed: false,
      enabled: false,
      capabilities: [],
    };

    const api = createMockExtensionsApi({
      getExtensionRepos: vi.fn().mockResolvedValue([repo]),
      getExtensions: vi.fn().mockResolvedValue([bundleA, bundleB, bundleC]),
      approveExtension: vi.fn().mockImplementation(
        () =>
          new Promise<ArrExtensionBundle>((resolve) => {
            resolveApproveA = resolve;
          }),
      ),
      installExtension: vi.fn().mockImplementation(
        () =>
          new Promise<ArrExtensionBundle>((resolve) => {
            resolveInstallA = resolve;
          }),
      ),
      deleteExtensionRepo: vi.fn().mockResolvedValue(undefined),
    });

    render(<ArrExtensionsView api={api} runnerName="phonarr-runner" trustGateName="TrustGate" />);

    const reviewButtons = await screen.findAllByRole('button', { name: 'Review Trust Gate' });
    fireEvent.click(reviewButtons[0]);
    const dialogA = screen.getByRole('dialog');
    fireEvent.click(within(dialogA).getByRole('button', { name: 'Approve' }));
    fireEvent.click(within(dialogA).getByRole('button', { name: 'Close modal' }));

    // Open Bundle B's review modal before Bundle A's approve resolves.
    fireEvent.click(reviewButtons[1]);
    expect(screen.getByRole('heading', { name: 'TrustGate — Bundle B' })).toBeInTheDocument();

    resolveApproveA({ ...bundleA, trustStatus: 'approved', enabled: true });
    await waitFor(() =>
      expect(screen.getByRole('status')).toHaveTextContent('Approved "Bundle A"'),
    );
    expect(screen.getByRole('heading', { name: 'TrustGate — Bundle B' })).toBeInTheDocument();

    // Start installing Bundle C, then delete its repo before install resolves.
    fireEvent.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Close modal' }));
    fireEvent.click(screen.getByRole('button', { name: 'Install' }));
    fireEvent.click(screen.getByRole('button', { name: 'Remove repository Main Repo' }));
    expect(await screen.findByRole('status')).toHaveTextContent('Removed repository "Main Repo".');

    resolveInstallA({ ...bundleC, installed: true, trustStatus: 'pending_approval' });
    await waitFor(() => expect(screen.queryByRole('dialog')).not.toBeInTheDocument());
  });

  it('dedupes added repositories by id and guards duplicate Enter submits while adding', async () => {
    let resolveAdd!: (value: ArrExtensionRepo) => void;
    const existingRepo: ArrExtensionRepo = {
      id: 'repo-1',
      name: 'Old Name',
      indexUrl: 'https://example.org/old.json',
      enabled: true,
    };
    const addExtensionRepo = vi.fn().mockImplementation(
      () =>
        new Promise<ArrExtensionRepo>((resolve) => {
          resolveAdd = resolve;
        }),
    );
    const api = createMockExtensionsApi({
      getExtensionRepos: vi.fn().mockResolvedValue([existingRepo]),
      addExtensionRepo,
    });

    render(<ArrExtensionsView api={api} runnerName="phonarr-runner" trustGateName="TrustGate" />);

    const nameInput = await screen.findByLabelText('Repository name');
    const urlInput = screen.getByLabelText('Repository index URL');
    fireEvent.change(nameInput, { target: { value: 'Updated Name' } });
    fireEvent.change(urlInput, { target: { value: 'https://example.org/new.json' } });

    const form = nameInput.closest('form');
    expect(form).not.toBeNull();
    fireEvent.submit(form!);
    fireEvent.submit(form!);

    expect(addExtensionRepo).toHaveBeenCalledTimes(1);

    resolveAdd({
      id: 'repo-1',
      name: 'Updated Name',
      indexUrl: 'https://example.org/new.json',
      enabled: true,
    });

    expect(await screen.findByText('Updated Name')).toBeInTheDocument();
    expect(screen.queryByText('Old Name')).not.toBeInTheDocument();
    expect(screen.getAllByRole('button', { name: /Remove repository/ })).toHaveLength(1);
  });

  it('shows a notice instead of opening ExtensionTrustModal behind an open ExtensionSettingsModal', async () => {
    let resolveInstall!: (value: ArrExtensionBundle) => void;
    const bundle: ArrExtensionBundle = {
      id: 'ext-install',
      repoId: 'repo-1',
      name: 'Pending Install',
      version: '1.0.0',
      sha256: '1234567890abcdef1234567890abcdef',
      trustStatus: 'pending_approval',
      bundleUrl: 'https://example.org/pending.px',
      installed: false,
      enabled: false,
      capabilities: [],
      settings: { region: 'jp' },
    };
    const api = createMockExtensionsApi({
      getExtensions: vi.fn().mockResolvedValue([bundle]),
      installExtension: vi.fn().mockImplementation(
        () =>
          new Promise<ArrExtensionBundle>((resolve) => {
            resolveInstall = resolve;
          }),
      ),
    });

    render(<ArrExtensionsView api={api} runnerName="phonarr-runner" trustGateName="TrustGate" />);

    fireEvent.click(await screen.findByRole('button', { name: 'Install' }));
    fireEvent.click(screen.getByRole('button', { name: 'Settings for Pending Install' }));
    expect(screen.getByRole('heading', { name: 'Settings — Pending Install' })).toBeInTheDocument();

    resolveInstall({ ...bundle, installed: true, trustStatus: 'pending_approval' });

    expect(await screen.findByRole('status')).toHaveTextContent(
      'Installed "Pending Install". Close Settings and select Review Trust Gate to approve it.',
    );
    expect(screen.getAllByRole('dialog')).toHaveLength(1);
    expect(screen.queryByRole('heading', { name: 'TrustGate — Pending Install' })).not.toBeInTheDocument();
  });

  it('renders Approve and Disable failures inside ExtensionTrustModal and clears stale error on reopen', async () => {
    const bundle: ArrExtensionBundle = {
      id: 'ext-fail',
      repoId: 'repo-1',
      name: 'Failing Bundle',
      version: '1.0.0',
      sha256: 'fedcba0987654321fedcba0987654321',
      trustStatus: 'pending_approval',
      bundleUrl: 'https://example.org/failing.px',
      installed: true,
      enabled: false,
      capabilities: [],
    };
    const api = createMockExtensionsApi({
      getExtensions: vi.fn().mockResolvedValue([bundle]),
      approveExtension: vi.fn().mockRejectedValue(new ApiError(403, 'Digest rejected')),
      disableExtension: vi.fn().mockRejectedValue(new ApiError(500, 'Disable failed on runner')),
    });

    render(<ArrExtensionsView api={api} runnerName="phonarr-runner" trustGateName="TrustGate" />);

    fireEvent.click(await screen.findByRole('button', { name: 'Review Trust Gate' }));
    const dialog = screen.getByRole('dialog');

    fireEvent.click(within(dialog).getByRole('button', { name: 'Approve' }));
    expect(await within(dialog).findByRole('alert')).toHaveTextContent('Digest rejected');
    expect(screen.getAllByRole('alert')).toHaveLength(1);

    fireEvent.click(within(dialog).getByRole('button', { name: 'Disable' }));
    expect(await within(dialog).findByRole('alert')).toHaveTextContent('Disable failed on runner');
    expect(screen.getAllByRole('alert')).toHaveLength(1);

    fireEvent.click(within(dialog).getByRole('button', { name: 'Close modal' }));
    expect(screen.queryByRole('alert')).not.toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: 'Review Trust Gate' }));
    expect(within(screen.getByRole('dialog')).queryByRole('alert')).not.toBeInTheDocument();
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
