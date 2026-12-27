import { ArrExtensionsView } from '@uniseerr/arr-ui';
import { api } from '../api/client';
import { EXTENSION_ECOSYSTEMS } from '../api/types';

export function ExtensionsView() {
  return (
    <ArrExtensionsView
      api={api}
      runnerName="inkarr-runner"
      trustGateName="UnisourceTrustGate"
      ecosystems={EXTENSION_ECOSYSTEMS}
      defaultEcosystem="aidoku"
      subtitle={
        <>
          Manage multi-ecosystem repositories (Aidoku, Paperback, Mangayomi, Tachi) gated by{' '}
          <span className="font-medium text-slate-200">UnisourceTrustGate</span> SHA-256
          verification.
        </>
      }
      awaitingReviewHint="Bundles cannot execute inside inkarr-runner until you verify their SHA-256 digest, ecosystem, and content rating."
      repoUrlPlaceholder="https://example.org/extensions/index.json"
      emptyBundlesMessage="No extension bundles found. Add a repository above to browse available bundles."
    />
  );
}
