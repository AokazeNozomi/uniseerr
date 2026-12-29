import { act, fireEvent, screen, waitFor, within } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import {
  buildCommonIntegrations,
  createArrBaseApi,
  type ArrExtensionBundle,
  type ArrExtensionRepo,
} from './api';
import { ArrExtensionsView } from './ExtensionsView';
import { ApiError } from './http';
import { arrQueryKeys, type ArrQueryApi } from './queries';
import { createMockArrApi, createTestQueryClient, renderWithProviders } from './test/renderWithProviders';

beforeEach(() => {
  window.localStorage.clear();
});

afterEach(() => {
  vi.useRealTimers();
  vi.restoreAllMocks();
});

function createMockExtensionsApi(overrides: Partial<ArrQueryApi> = {}): ArrQueryApi {
  return createMockArrApi({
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
  });
}

function renderExtensions(
  api: ArrQueryApi,
  props: Partial<Parameters<typeof ArrExtensionsView>[0]> = {},
) {
  return renderWithProviders(
    <ArrExtensionsView
      runnerName="phonarr-runner"
      trustGateName="TrustGate"
      {...props}
    />,
    { api, initialEntries: ['/extensions'] },
  );
}

describe('ArrExtensionsView', () => {
  it('defaults to Installed tab when installed bundles exist and Available when none are installed', async () => {
    const installedBundle: ArrExtensionBundle = {
      id: 'ext-inst',
      repoId: 'repo-1',
      name: 'Installed Source',
      version: '1.0.0',
      sha256: 'a'.repeat(32),
      trustStatus: 'approved',
      bundleUrl: 'https://example.org/inst.px',
      installed: true,
      enabled: true,
      capabilities: [],
    };
    const availableBundle: ArrExtensionBundle = {
      id: 'ext-avail',
      repoId: 'repo-1',
      name: 'Available Source',
      version: '1.0.0',
      sha256: '',
      trustStatus: 'pending_approval',
      bundleUrl: 'https://example.org/avail.px',
      installed: false,
      enabled: false,
      capabilities: [],
    };

    const { unmount } = renderExtensions(
      createMockExtensionsApi({
        getExtensions: vi.fn().mockResolvedValue([installedBundle, availableBundle]),
      }),
    );

    expect(await screen.findByText('Installed Source')).toBeInTheDocument();
    expect(screen.getByRole('tab', { name: /Installed/ })).toHaveAttribute('aria-selected', 'true');
    expect(screen.queryByText('Available Source')).not.toBeInTheDocument();
    unmount();

    renderExtensions(
      createMockExtensionsApi({
        getExtensions: vi.fn().mockResolvedValue([availableBundle]),
      }),
    );
    expect(await screen.findByText('Available Source')).toBeInTheDocument();
    expect(screen.getByRole('tab', { name: /Available/ })).toHaveAttribute('aria-selected', 'true');
    const row = screen.getByText('Available Source').closest('tr')!;
    expect(within(row).queryByText('Available')).not.toBeInTheDocument();
    expect(within(row).getByRole('button', { name: 'Install' })).toBeInTheDocument();
  });

  it('keeps technical metadata inside Inspect/Trust Gate modals and off table rows', async () => {
    const bundle: ArrExtensionBundle = {
      id: 'ext-px',
      repoId: 'repo-px',
      name: 'Sample PX',
      version: 'v2.1.0',
      apiFamily: 'aidoku-wasm',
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
    const writeText = vi.fn().mockResolvedValue(undefined);
    Object.defineProperty(navigator, 'clipboard', {
      configurable: true,
      value: { writeText },
    });

    renderExtensions(
      createMockExtensionsApi({
        getExtensions: vi.fn().mockResolvedValue([bundle]),
      }),
    );

    expect(await screen.findByText('Sample PX')).toBeInTheDocument();
    const table = screen.getByRole('table');
    expect(within(table).getByText('v2.1.0')).toBeInTheDocument();
    expect(within(table).queryByText(/aidoku-wasm/)).not.toBeInTheDocument();
    expect(within(table).queryByText(/1234567890/)).not.toBeInTheDocument();
    expect(within(table).queryByText(/api\.example\.org/)).not.toBeInTheDocument();
    expect(within(table).queryByText(/JP Proxy/i)).not.toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: 'Review Trust Gate' }));
    const dialog = screen.getByRole('dialog');
    expect(within(dialog).getByText('Allowed Hosts (egress allowlist)')).toBeInTheDocument();
    expect(within(dialog).getByText('api.example.org')).toBeInTheDocument();
    expect(within(dialog).getByText('JP Proxy Policy')).toBeInTheDocument();
    expect(within(dialog).getByText('fallback_403_451')).toBeInTheDocument();
    expect(within(dialog).getByText('aidoku-wasm')).toBeInTheDocument();

    fireEvent.click(within(dialog).getByRole('button', { name: 'Copy SHA-256 digest' }));
    await waitFor(() => expect(writeText).toHaveBeenCalledWith(bundle.sha256));
    expect(within(dialog).getByText('Copied')).toBeInTheDocument();
    expect(await screen.findByRole('status')).toHaveTextContent('Copied SHA-256 digest.');
  });

  it('paginates 120+ extensions at 50/page, debounces search, and persists Language filter in localStorage', async () => {
    const items: ArrExtensionBundle[] = Array.from({ length: 125 }, (_, index) => {
      const padded = String(index + 1).padStart(3, '0');
      return {
        id: `ext-${padded}`,
        repoId: 'repo-1',
        name: `Source ${padded}`,
        version: '1.0.0',
        sha256: '',
        languages: index % 2 === 0 ? ['en'] : ['ja'],
        contentRating: index % 3 === 0 ? 'safe' : 'suggestive',
        trustStatus: 'pending_approval',
        bundleUrl: `https://example.org/${padded}.aix`,
        installed: false,
        enabled: false,
        capabilities: [],
      };
    });

    const api = createMockExtensionsApi({
      getExtensions: vi.fn().mockResolvedValue(items),
    });

    const { unmount } = renderExtensions(api, { runnerName: 'inkarr-runner' });

    expect(await screen.findByText('Showing 1–50 of 125')).toBeInTheDocument();
    expect(screen.getByText('Page 1 of 3')).toBeInTheDocument();
    expect(screen.getByText('Source 001')).toBeInTheDocument();
    expect(screen.queryByText('Source 051')).not.toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: 'Next' }));
    expect(screen.getByText('Showing 51–100 of 125')).toBeInTheDocument();
    expect(screen.getByText('Source 051')).toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: 'Language filter' }));
    fireEvent.click(screen.getByRole('option', { name: 'ja' }));
    expect(window.localStorage.getItem('arr-ui.extensions.languageFilter')).toBe('ja');
    expect(screen.getByText('Showing 1–50 of 62')).toBeInTheDocument();

    unmount();
    renderExtensions(api, { runnerName: 'inkarr-runner' });
    expect(await screen.findByText('Showing 1–50 of 62')).toBeInTheDocument();

    vi.useFakeTimers();
    fireEvent.change(screen.getByLabelText('Filter extensions'), {
      target: { value: 'Source 002' },
    });
    expect(screen.getByText('Showing 1–50 of 62')).toBeInTheDocument();
    act(() => {
      vi.advanceTimersByTime(150);
    });
    expect(screen.getByText('Showing 1–1 of 1')).toBeInTheDocument();
    expect(screen.getByText('Source 002')).toBeInTheDocument();
  });

  it('uses collapsible Repositories section, + Add Repo modal, and ConfirmDialog on repo delete', async () => {
    const repo: ArrExtensionRepo = {
      id: 'repo-1',
      name: 'Main Repo',
      indexUrl: 'https://example.org/index.json',
      ecosystem: 'aidoku',
      enabled: true,
    };
    const deleteExtensionRepo = vi.fn().mockResolvedValue(undefined);
    const addExtensionRepo = vi.fn().mockResolvedValue({
      id: 'repo-2',
      name: 'Second Repo',
      indexUrl: 'https://example.org/second.json',
      ecosystem: 'paperback',
      enabled: true,
    });
    const api = createMockExtensionsApi({
      getExtensionRepos: vi.fn().mockResolvedValue([repo]),
      addExtensionRepo,
      deleteExtensionRepo,
    });

    renderExtensions(api, {
      runnerName: 'inkarr-runner',
      trustGateName: 'UnisourceTrustGate',
      ecosystems: ['aidoku', 'paperback'],
    });

    const toggle = await screen.findByRole('button', { name: /Repositories/ });
    expect(toggle).toHaveAttribute('aria-expanded', 'false');
    expect(screen.queryByText('Main Repo')).not.toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: 'Add Repo' }));
    const addDialog = screen.getByRole('dialog', { name: 'Add Repository' });
    fireEvent.change(within(addDialog).getByLabelText('Repository name'), {
      target: { value: 'Second Repo' },
    });
    fireEvent.change(within(addDialog).getByLabelText('Repository index URL'), {
      target: { value: 'https://example.org/second.json' },
    });
    fireEvent.change(within(addDialog).getByLabelText('Repository ecosystem'), {
      target: { value: 'paperback' },
    });
    fireEvent.click(within(addDialog).getByRole('button', { name: 'Add Repository' }));

    await waitFor(() =>
      expect(addExtensionRepo).toHaveBeenCalledWith({
        name: 'Second Repo',
        indexUrl: 'https://example.org/second.json',
        ecosystem: 'paperback',
      }),
    );
    expect(await screen.findByText('Second Repo')).toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: 'Remove repository Main Repo' }));
    const confirmDialog = screen.getByRole('dialog', { name: 'Remove repository?' });
    expect(deleteExtensionRepo).not.toHaveBeenCalled();

    fireEvent.click(within(confirmDialog).getByRole('button', { name: 'Cancel' }));
    expect(deleteExtensionRepo).not.toHaveBeenCalled();

    fireEvent.click(screen.getByRole('button', { name: 'Remove repository Main Repo' }));
    fireEvent.click(
      within(screen.getByRole('dialog', { name: 'Remove repository?' })).getByRole('button', {
        name: 'Remove',
      }),
    );
    await waitFor(() => expect(deleteExtensionRepo).toHaveBeenCalledWith('repo-1'));
    expect(await screen.findByText('Removed repository "Main Repo".')).toBeInTheDocument();
  });

  it('allows blank repository name on Add Repo, immediately displays auto-synced bundles, and shows error toast on syncError', async () => {
    const syncedBundle: ArrExtensionBundle = {
      id: 'ext-auto',
      repoId: 'repo-auto',
      name: 'Auto Synced Bundle',
      version: '1.0.0',
      sha256: 'aaaa1111bbbb2222',
      trustStatus: 'pending_approval',
      bundleUrl: 'https://example.org/auto.px',
      installed: false,
      enabled: false,
      capabilities: [],
    };
    const addExtensionRepo = vi
      .fn()
      .mockResolvedValueOnce({
        id: 'repo-auto',
        name: 'Detected Repo',
        indexUrl: 'https://example.org/auto/index.json',
        enabled: true,
        synced: 1,
      })
      .mockResolvedValueOnce({
        id: 'repo-fail',
        name: 'offline',
        indexUrl: 'https://example.org/offline/index.json',
        enabled: true,
        synced: 0,
        syncError: 'Upstream returned 502',
      });
    const getExtensions = vi
      .fn<() => Promise<ArrExtensionBundle[]>>()
      .mockResolvedValueOnce([])
      .mockResolvedValue([syncedBundle]);
    const api = createMockExtensionsApi({
      addExtensionRepo,
      getExtensions,
    });

    renderExtensions(api);

    await screen.findByRole('button', { name: 'Add Repo' });
    fireEvent.click(screen.getByRole('button', { name: 'Add Repo' }));
    const addDialog = screen.getByRole('dialog', { name: 'Add Repository' });
    expect(within(addDialog).getByText('Repository name (optional)')).toBeInTheDocument();
    const nameInput = within(addDialog).getByLabelText('Repository name');
    expect(nameInput).not.toBeRequired();
    expect(nameInput).toHaveAttribute('placeholder', 'Auto-detected if left blank');

    fireEvent.change(within(addDialog).getByLabelText('Repository index URL'), {
      target: { value: 'https://example.org/auto/index.json' },
    });
    fireEvent.click(within(addDialog).getByRole('button', { name: 'Add Repository' }));

    await waitFor(() =>
      expect(addExtensionRepo).toHaveBeenCalledWith({
        name: undefined,
        indexUrl: 'https://example.org/auto/index.json',
      }),
    );
    expect(await screen.findByText('Auto Synced Bundle')).toBeInTheDocument();
    expect(await screen.findByText('Added "Detected Repo" (1 extension).')).toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: 'Add Repo' }));
    const secondDialog = screen.getByRole('dialog', { name: 'Add Repository' });
    fireEvent.change(within(secondDialog).getByLabelText('Repository index URL'), {
      target: { value: 'https://example.org/offline/index.json' },
    });
    fireEvent.click(within(secondDialog).getByRole('button', { name: 'Add Repository' }));

    await waitFor(() => expect(addExtensionRepo).toHaveBeenCalledTimes(2));
    expect(await screen.findByText('offline')).toBeInTheDocument();
    expect(await screen.findByRole('alert')).toHaveTextContent('Upstream returned 502');
  });

  it('surfaces non-ApiError save errors inside ExtensionSettingsModal without duplicating a page banner', async () => {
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

    renderExtensions(api);

    fireEvent.click(await screen.findByRole('button', { name: 'Settings for Sample Ext' }));
    const dialog = screen.getByRole('dialog');
    fireEvent.change(within(dialog).getByLabelText('region'), { target: { value: 'us' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save Settings' }));

    await waitFor(() =>
      expect(within(dialog).getByRole('alert')).toHaveTextContent('Validation rejected'),
    );
    expect(screen.getAllByRole('alert')).toHaveLength(1);

    fireEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));
    expect(screen.queryByRole('alert')).not.toBeInTheDocument();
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
    const api = createMockExtensionsApi({
      getExtensions: vi.fn().mockResolvedValue([bundle]),
      disableExtension: vi.fn().mockResolvedValue({ ...bundle, trustStatus: 'disabled' }),
      installExtension: vi.fn().mockResolvedValue(bundle),
    });

    renderExtensions(api);

    expect(await screen.findByText('Pending Uninstalled')).toBeInTheDocument();
    fireEvent.click(screen.getByRole('button', { name: 'Review Trust Gate' }));
    const dialog = screen.getByRole('dialog');
    fireEvent.click(within(dialog).getByRole('button', { name: 'Disable' }));

    expect(await screen.findByRole('status')).toHaveTextContent('Disabled "Pending Uninstalled".');
    const installButton = screen.getByRole('button', { name: 'Install' });
    fireEvent.click(installButton);
    await waitFor(() => expect(api.installExtension).toHaveBeenCalledWith('ext-uninstalled'));
  });

  it('reconciles open Trust Gate modal against synced results and guards async approve/install races', async () => {
    let resolveApprove!: (value: ArrExtensionBundle) => void;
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
      sha256: '1111111111111111',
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
    const syncedA: ArrExtensionBundle = {
      ...bundleA,
      version: '2.0.0',
      sha256: '2222222222222222',
      trustStatus: 'digest_changed',
      previousSha256: '1111111111111111',
    };

    const api = createMockExtensionsApi({
      getExtensionRepos: vi.fn().mockResolvedValue([repo]),
      getExtensions: vi.fn().mockResolvedValue([bundleA, bundleB]),
      syncExtensionRepo: vi.fn().mockResolvedValue([syncedA]),
      approveExtension: vi.fn().mockImplementation(
        () =>
          new Promise<ArrExtensionBundle>((resolve) => {
            resolveApprove = resolve;
          }),
      ),
    });

    renderExtensions(api);

    const reviewButtons = await screen.findAllByRole('button', { name: 'Review Trust Gate' });
    fireEvent.click(reviewButtons[0]);
    const dialogA = screen.getByRole('dialog');
    expect(within(dialogA).getByText('1111111111111111')).toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: /Repositories/ }));
    fireEvent.click(screen.getByRole('button', { name: 'Sync repository Main Repo' }));
    expect(await within(dialogA).findByText('2222222222222222')).toBeInTheDocument();

    fireEvent.click(within(dialogA).getByRole('button', { name: 'Approve' }));
    await waitFor(() => expect(api.approveExtension).toHaveBeenCalledTimes(1));
    fireEvent.click(within(dialogA).getByRole('button', { name: 'Close modal' }));

    fireEvent.click(reviewButtons[1]);
    expect(screen.getByRole('heading', { name: 'TrustGate — Bundle B' })).toBeInTheDocument();

    resolveApprove({ ...syncedA, trustStatus: 'approved', enabled: true });
    expect(await screen.findByText(/Approved "Bundle A"/)).toBeInTheDocument();
    expect(screen.getByRole('heading', { name: 'TrustGate — Bundle B' })).toBeInTheDocument();
  });

  it('closes open Trust Gate modal when repo sync prunes an uninstalled pending_approval bundle', async () => {
    const repo: ArrExtensionRepo = {
      id: 'repo-prune',
      name: 'Prune Repo',
      indexUrl: 'https://example.org/prune/index.json',
      enabled: true,
    };
    const pendingBundle: ArrExtensionBundle = {
      id: 'ext-pruned',
      repoId: 'repo-prune',
      name: 'Ephemeral Bundle',
      version: '1.0.0',
      sha256: '3333333333333333',
      trustStatus: 'pending_approval',
      bundleUrl: 'https://example.org/ephemeral.px',
      installed: false,
      enabled: false,
      capabilities: [],
    };
    const api = createMockExtensionsApi({
      getExtensionRepos: vi.fn().mockResolvedValue([repo]),
      getExtensions: vi.fn().mockResolvedValue([pendingBundle]),
      syncExtensionRepo: vi.fn().mockResolvedValue([]),
    });

    renderExtensions(api);

    fireEvent.click(await screen.findByRole('button', { name: 'Review Trust Gate' }));
    expect(screen.getByRole('heading', { name: 'TrustGate — Ephemeral Bundle' })).toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: /Repositories/ }));
    fireEvent.click(screen.getByRole('button', { name: 'Sync repository Prune Repo' }));
    await waitFor(() => {
      expect(
        screen.queryByRole('heading', { name: 'TrustGate — Ephemeral Bundle' }),
      ).not.toBeInTheDocument();
    });
  });

  it('refreshes extension list and keeps error visible inside open Trust Gate modal when approve fails', async () => {
    const bundleV1: ArrExtensionBundle = {
      id: 'ext-stale',
      repoId: 'repo-1',
      name: 'Stale Bundle',
      version: '1.0.0',
      sha256: '1111111111111111',
      trustStatus: 'pending_approval',
      bundleUrl: 'https://example.org/stale.px',
      installed: true,
      enabled: false,
      capabilities: [],
    };
    const bundleV2: ArrExtensionBundle = {
      ...bundleV1,
      version: '2.0.0',
      sha256: '9999999999999999',
      trustStatus: 'digest_changed',
      previousSha256: '1111111111111111',
    };
    const getExtensions = vi
      .fn<() => Promise<ArrExtensionBundle[]>>()
      .mockResolvedValueOnce([bundleV1])
      .mockResolvedValueOnce([bundleV2]);

    const api = createMockExtensionsApi({
      getExtensions,
      approveExtension: vi.fn().mockRejectedValue(new ApiError(409, 'Digest changed')),
    });

    renderExtensions(api);

    fireEvent.click(await screen.findByRole('button', { name: 'Review Trust Gate' }));
    const dialog = screen.getByRole('dialog');
    expect(within(dialog).getByText('1111111111111111')).toBeInTheDocument();

    fireEvent.click(within(dialog).getByRole('button', { name: 'Approve' }));
    expect(await within(dialog).findByText('9999999999999999')).toBeInTheDocument();
    expect(within(dialog).getByText('Digest changed')).toBeInTheDocument();
    expect(getExtensions).toHaveBeenCalledTimes(2);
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

    renderExtensions(api);

    fireEvent.click(await screen.findByRole('button', { name: 'Review Trust Gate' }));
    const dialog = screen.getByRole('dialog');

    fireEvent.click(within(dialog).getByRole('button', { name: 'Approve' }));
    expect(await within(dialog).findByRole('alert')).toHaveTextContent('Digest rejected');

    fireEvent.click(within(dialog).getByRole('button', { name: 'Disable' }));
    expect(await within(dialog).findByRole('alert')).toHaveTextContent('Disable failed on runner');

    fireEvent.click(within(dialog).getByRole('button', { name: 'Close modal' }));
    fireEvent.click(screen.getByRole('button', { name: 'Review Trust Gate' }));
    expect(within(screen.getByRole('dialog')).queryByRole('alert')).not.toBeInTheDocument();
  });

  it('keeps open Trust Gate modal when concurrent sync finishes for an unrelated repo', async () => {
    const repoA: ArrExtensionRepo = {
      id: 'repo-a',
      name: 'Repo A',
      indexUrl: 'https://example.org/a/index.json',
      enabled: true,
    };
    const repoB: ArrExtensionRepo = {
      id: 'repo-b',
      name: 'Repo B',
      indexUrl: 'https://example.org/b/index.json',
      enabled: true,
    };
    const bundleA: ArrExtensionBundle = {
      id: 'ext-a',
      repoId: 'repo-a',
      name: 'Bundle A',
      version: '1.0.0',
      sha256: '1111111111111111',
      trustStatus: 'pending_approval',
      bundleUrl: 'https://example.org/a.px',
      installed: true,
      enabled: false,
      capabilities: [],
    };
    const bundleB: ArrExtensionBundle = {
      id: 'ext-b',
      repoId: 'repo-b',
      name: 'Bundle B',
      version: '1.0.0',
      sha256: '2222222222222222',
      trustStatus: 'pending_approval',
      bundleUrl: 'https://example.org/b.px',
      installed: false,
      enabled: false,
      capabilities: [],
    };
    let resolveSyncB!: (items: ArrExtensionBundle[]) => void;

    const api = createMockExtensionsApi({
      getExtensionRepos: vi.fn().mockResolvedValue([repoA, repoB]),
      getExtensions: vi.fn().mockResolvedValue([bundleA, bundleB]),
      syncExtensionRepo: vi.fn().mockImplementation(
        () =>
          new Promise<ArrExtensionBundle[]>((resolve) => {
            resolveSyncB = resolve;
          }),
      ),
    });

    renderExtensions(api);
    fireEvent.click(await screen.findByRole('button', { name: /Repositories/ }));
    fireEvent.click(await screen.findByRole('button', { name: 'Sync repository Repo B' }));
    await waitFor(() => expect(api.syncExtensionRepo).toHaveBeenCalledWith('repo-b'));

    fireEvent.click(screen.getByRole('button', { name: 'Review Trust Gate' }));
    expect(screen.getByRole('heading', { name: 'TrustGate — Bundle A' })).toBeInTheDocument();

    act(() => {
      resolveSyncB([]);
    });

    await waitFor(() => {
      expect(screen.getByRole('heading', { name: 'TrustGate — Bundle A' })).toBeInTheDocument();
    });
  });

  it('invalidates and refetches extensions on repo sync when extensions cache is undefined', async () => {
    const repoA: ArrExtensionRepo = {
      id: 'repo-a',
      name: 'Repo A',
      indexUrl: 'https://example.org/a/index.json',
      enabled: true,
    };
    const repoB: ArrExtensionRepo = {
      id: 'repo-b',
      name: 'Repo B',
      indexUrl: 'https://example.org/b/index.json',
      enabled: true,
    };
    const bundleA: ArrExtensionBundle = {
      id: 'ext-a',
      repoId: 'repo-a',
      name: 'Bundle A',
      version: '1.0.0',
      sha256: '1111111111111111',
      trustStatus: 'pending_approval',
      bundleUrl: 'https://example.org/a.px',
      installed: false,
      enabled: false,
      capabilities: [],
    };
    const bundleB: ArrExtensionBundle = {
      id: 'ext-b',
      repoId: 'repo-b',
      name: 'Bundle B',
      version: '1.0.0',
      sha256: '2222222222222222',
      trustStatus: 'pending_approval',
      bundleUrl: 'https://example.org/b.px',
      installed: false,
      enabled: false,
      capabilities: [],
    };
    const getExtensions = vi
      .fn<(signal?: AbortSignal) => Promise<ArrExtensionBundle[]>>()
      .mockImplementationOnce(
        (signal) =>
          new Promise<ArrExtensionBundle[]>((_resolve, reject) => {
            signal?.addEventListener(
              'abort',
              () => reject(new DOMException('The operation was aborted.', 'AbortError')),
              { once: true },
            );
          }),
      )
      .mockResolvedValue([bundleA, bundleB]);

    const api = createMockExtensionsApi({
      getExtensionRepos: vi.fn().mockResolvedValue([repoA, repoB]),
      getExtensions,
      syncExtensionRepo: vi.fn().mockResolvedValue([bundleA]),
    });

    renderExtensions(api);
    fireEvent.click(await screen.findByRole('button', { name: /Repositories/ }));
    fireEvent.click(await screen.findByRole('button', { name: 'Sync repository Repo A' }));

    expect(await screen.findByText('Bundle A')).toBeInTheDocument();
    expect(await screen.findByText('Bundle B')).toBeInTheDocument();
    expect(getExtensions).toHaveBeenCalledTimes(2);
  });

  it('invalidates and refetches extensions on repo delete when extensions cache is undefined', async () => {
    const repoA: ArrExtensionRepo = {
      id: 'repo-a',
      name: 'Repo A',
      indexUrl: 'https://example.org/a/index.json',
      enabled: true,
    };
    const repoB: ArrExtensionRepo = {
      id: 'repo-b',
      name: 'Repo B',
      indexUrl: 'https://example.org/b/index.json',
      enabled: true,
    };
    const bundleB: ArrExtensionBundle = {
      id: 'ext-b',
      repoId: 'repo-b',
      name: 'Bundle B',
      version: '1.0.0',
      sha256: '2222222222222222',
      trustStatus: 'pending_approval',
      bundleUrl: 'https://example.org/b.px',
      installed: false,
      enabled: false,
      capabilities: [],
    };
    const getExtensions = vi
      .fn<(signal?: AbortSignal) => Promise<ArrExtensionBundle[]>>()
      .mockImplementationOnce(
        (signal) =>
          new Promise<ArrExtensionBundle[]>((_resolve, reject) => {
            signal?.addEventListener(
              'abort',
              () => reject(new DOMException('The operation was aborted.', 'AbortError')),
              { once: true },
            );
          }),
      )
      .mockResolvedValue([bundleB]);

    const api = createMockExtensionsApi({
      getExtensionRepos: vi.fn().mockResolvedValue([repoA, repoB]),
      getExtensions,
      deleteExtensionRepo: vi.fn().mockResolvedValue(undefined),
    });

    renderExtensions(api);
    fireEvent.click(await screen.findByRole('button', { name: /Repositories/ }));
    fireEvent.click(await screen.findByRole('button', { name: 'Remove repository Repo A' }));
    fireEvent.click(
      within(screen.getByRole('dialog', { name: 'Remove repository?' })).getByRole('button', {
        name: 'Remove',
      }),
    );

    expect(await screen.findByText('Removed repository "Repo A".')).toBeInTheDocument();
    expect(await screen.findByText('Bundle B')).toBeInTheDocument();
    expect(getExtensions).toHaveBeenCalledTimes(2);
  });

  it('invalidates instead of writing [updated] when extensions cache is undefined during approve or disable', async () => {
    const bundleA: ArrExtensionBundle = {
      id: 'ext-a',
      repoId: 'repo-1',
      name: 'Bundle A',
      version: '1.0.0',
      sha256: '1111111111111111',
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
      sha256: '2222222222222222',
      trustStatus: 'pending_approval',
      bundleUrl: 'https://example.org/b.px',
      installed: true,
      enabled: false,
      capabilities: [],
    };
    const approvedA: ArrExtensionBundle = { ...bundleA, trustStatus: 'approved', enabled: true };
    const disabledB: ArrExtensionBundle = { ...bundleB, trustStatus: 'disabled', enabled: false };

    let resolveApprove!: (value: ArrExtensionBundle) => void;
    let resolveDisable!: (value: ArrExtensionBundle) => void;

    const queryClient = createTestQueryClient();
    const invalidateSpy = vi.spyOn(queryClient, 'invalidateQueries');
    const setQueryDataSpy = vi.spyOn(queryClient, 'setQueryData');

    const getExtensions = vi
      .fn<() => Promise<ArrExtensionBundle[]>>()
      .mockResolvedValueOnce([bundleA, bundleB])
      .mockResolvedValueOnce([approvedA, bundleB])
      .mockResolvedValue([approvedA, disabledB]);

    const api = createMockExtensionsApi({
      getExtensions,
      approveExtension: vi.fn(
        () =>
          new Promise<ArrExtensionBundle>((resolve) => {
            resolveApprove = resolve;
          }),
      ),
      disableExtension: vi.fn(
        () =>
          new Promise<ArrExtensionBundle>((resolve) => {
            resolveDisable = resolve;
          }),
      ),
    });

    renderWithProviders(
      <ArrExtensionsView runnerName="phonarr-runner" trustGateName="TrustGate" />,
      { api, queryClient, initialEntries: ['/extensions'] },
    );

    const reviewButtons = await screen.findAllByRole('button', { name: 'Review Trust Gate' });
    fireEvent.click(reviewButtons[0]);
    fireEvent.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Approve' }));
    await waitFor(() => expect(api.approveExtension).toHaveBeenCalledTimes(1));

    queryClient.removeQueries({ queryKey: arrQueryKeys.extensions });
    setQueryDataSpy.mockClear();
    invalidateSpy.mockClear();

    resolveApprove(approvedA);
    await waitFor(() =>
      expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: arrQueryKeys.extensions }),
    );
    expect(setQueryDataSpy).not.toHaveBeenCalledWith(arrQueryKeys.extensions, [approvedA]);
    expect(await screen.findByText('Bundle B')).toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: 'Review Trust Gate' }));
    fireEvent.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Disable' }));
    await waitFor(() => expect(api.disableExtension).toHaveBeenCalledTimes(1));

    queryClient.removeQueries({ queryKey: arrQueryKeys.extensions });
    setQueryDataSpy.mockClear();
    invalidateSpy.mockClear();

    resolveDisable(disabledB);
    await waitFor(() =>
      expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: arrQueryKeys.extensions }),
    );
    expect(setQueryDataSpy).not.toHaveBeenCalledWith(arrQueryKeys.extensions, [disabledB]);
    expect(await screen.findByText('Bundle A')).toBeInTheDocument();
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

  it('forwards AbortSignal across all base API methods', async () => {
    const controller = new AbortController();
    const fetchSpy = vi.spyOn(globalThis, 'fetch').mockImplementation(async () =>
      new Response(JSON.stringify({ items: [], settings: {}, setupRequired: false, authenticated: true }), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      }),
    );

    const baseApi = createArrBaseApi();
    const signal = controller.signal;
    await Promise.all([
      baseApi.getAuthStatus(signal),
      baseApi.setup({ username: 'a', password: 'b' }, signal),
      baseApi.login({ username: 'a', password: 'b' }, signal),
      baseApi.logout(signal),
      baseApi.getQueue(signal),
      baseApi.getRequests(signal),
      baseApi.cancelRequest('r1', signal),
      baseApi.createRequest({ externalId: 'e1', title: 'T', requestedBy: 'u' }, signal),
      baseApi.searchReleases('q', signal),
      baseApi.getExtensionRepos(signal),
      baseApi.addExtensionRepo({ indexUrl: 'https://example.org/i.json' }, signal),
      baseApi.deleteExtensionRepo('repo-1', signal),
      baseApi.syncExtensionRepo('repo-1', signal),
      baseApi.getExtensions(signal),
      baseApi.installExtension('ext-1', signal),
      baseApi.approveExtension('ext-1', 'sha', signal),
      baseApi.disableExtension('ext-1', signal),
      baseApi.updateExtensionSettings('ext-1', { k: 'v' }, signal),
      baseApi.getSystemSummary(signal),
      baseApi.getRawSettings(signal),
      baseApi.updateRawSettings({ k: 'v' }, signal),
    ]);

    expect(fetchSpy).toHaveBeenCalledTimes(21);
    for (const [, init] of fetchSpy.mock.calls) {
      expect(init?.signal).toBe(signal);
    }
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
