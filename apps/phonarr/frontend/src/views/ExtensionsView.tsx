import { useEffect, useMemo, useRef } from 'react';
import {
  ArrExtensionsView,
  type ArrExtensionBundle,
  type ArrExtensionsApi,
} from '@uniseerr/arr-ui';
import { api } from '../api/client';

export function countActionableReviews(bundles: readonly ArrExtensionBundle[]): number {
  let count = 0;
  for (const bundle of bundles) {
    if (
      bundle.trustStatus === 'digest_changed' ||
      (bundle.installed && bundle.trustStatus === 'pending_approval')
    ) {
      count += 1;
    }
  }
  return count;
}

export interface ExtensionsViewProps {
  onReviewCountChange?: (count: number) => void;
}

export function ExtensionsView({ onReviewCountChange }: ExtensionsViewProps = {}) {
  const onReviewCountChangeRef = useRef(onReviewCountChange);
  const mountedRef = useRef(true);
  const bundlesRef = useRef<Map<string, ArrExtensionBundle>>(new Map());

  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
    };
  }, []);

  useEffect(() => {
    onReviewCountChangeRef.current = onReviewCountChange;
  }, [onReviewCountChange]);

  const trackedApi = useMemo<ArrExtensionsApi>(() => {
    const emitCount = () => {
      if (!mountedRef.current) return;
      onReviewCountChangeRef.current?.(
        countActionableReviews(Array.from(bundlesRef.current.values())),
      );
    };
    const upsertOne = (bundle: ArrExtensionBundle) => {
      bundlesRef.current.set(bundle.id, bundle);
      emitCount();
      return bundle;
    };

    return {
      getExtensionRepos: api.getExtensionRepos,
      addExtensionRepo: api.addExtensionRepo,
      async deleteExtensionRepo(repoId: string) {
        await api.deleteExtensionRepo(repoId);
        for (const [id, bundle] of bundlesRef.current.entries()) {
          if (bundle.repoId === repoId) {
            bundlesRef.current.delete(id);
          }
        }
        emitCount();
      },
      async syncExtensionRepo(repoId: string) {
        const synced = await api.syncExtensionRepo(repoId);
        const syncedById = new Set(synced.map((bundle) => bundle.id));
        for (const [id, bundle] of bundlesRef.current.entries()) {
          if (
            bundle.repoId === repoId &&
            !bundle.installed &&
            bundle.trustStatus === 'pending_approval' &&
            !syncedById.has(id)
          ) {
            bundlesRef.current.delete(id);
          }
        }
        for (const bundle of synced) {
          bundlesRef.current.set(bundle.id, bundle);
        }
        emitCount();
        return synced;
      },
      async getExtensions() {
        const items = await api.getExtensions();
        bundlesRef.current = new Map(items.map((item) => [item.id, item]));
        emitCount();
        return items;
      },
      async installExtension(extensionId: string) {
        return upsertOne(await api.installExtension(extensionId));
      },
      async approveExtension(extensionId: string, expectedSha256: string) {
        return upsertOne(await api.approveExtension(extensionId, expectedSha256));
      },
      async disableExtension(extensionId: string) {
        return upsertOne(await api.disableExtension(extensionId));
      },
      async updateExtensionSettings(extensionId: string, settings: Record<string, unknown>) {
        return upsertOne(await api.updateExtensionSettings(extensionId, settings));
      },
    };
  }, []);

  return (
    <ArrExtensionsView
      api={trackedApi}
      runnerName="phonarr-runner"
      trustGateName="TrustGate"
      repoUrlPlaceholder="https://example.org/phonarr-extensions/index.json"
      emptyBundlesMessage={
        <>
          No extension bundles found. Add a repository above to browse available{' '}
          <code className="text-amber-300">.px</code> bundles.
        </>
      }
      awaitingReviewHint="Bundles cannot execute inside phonarr-runner until you verify their SHA-256 digest and allowed hosts."
    />
  );
}
