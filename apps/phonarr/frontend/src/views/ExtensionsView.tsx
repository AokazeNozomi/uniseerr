import { ArrExtensionsView } from '@uniseerr/arr-ui';
import { api } from '../api/client';

export function ExtensionsView() {
  return (
    <ArrExtensionsView
      api={api}
      runnerName="phonarr-runner"
      trustGateName="TrustGate"
      repoUrlPlaceholder="https://example.org/phonarr-extensions/index.json"
      subtitle={
        <>
          Manage external <code className="text-indigo-300">.px</code> repositories gated by{' '}
          <span className="font-medium text-slate-200">TrustGate</span> SHA-256 verification.
        </>
      }
      emptyBundlesMessage={
        <>
          No extension bundles found. Add a repository above to browse available{' '}
          <code className="text-slate-400">.px</code> bundles.
        </>
      }
      awaitingReviewHint="Bundles cannot execute inside phonarr-runner until you verify their SHA-256 digest and allowed hosts."
    />
  );
}
