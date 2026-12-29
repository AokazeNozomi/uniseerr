import { Modal } from '@uniseerr/arr-ui/primitives';
import { useState, type FormEvent } from 'react';
import type { MediaDomain, MediaRequest, ServiceInstance, ServiceInstanceKind } from '../../core/api/types';

export const ACQUISITION_MEDIA_TYPES: Readonly<
  Partial<Record<ServiceInstanceKind, readonly MediaDomain[]>>
> = {
  radarr: ['movie'],
  sonarr: ['tv', 'anime'],
  whisparr: ['tv'],
  scryer: ['movie', 'tv', 'anime'],
  inkarr: ['manga'],
  phonarr: ['audio'],
};

export function EditRequestModal({
  request,
  instances,
  effectiveAllowAdult,
  isPending,
  onClose,
  onSave,
}: {
  request: MediaRequest;
  instances: ServiceInstance[];
  effectiveAllowAdult: boolean;
  isPending: boolean;
  onClose: () => void;
  onSave: (id: string, payload: Record<string, unknown>) => void;
}) {
  const [targetInstanceId, setTargetInstanceId] = useState(request.targetInstanceId ?? '');
  const [qualityProfileId, setQualityProfileId] = useState(
    request.qualityProfileId !== undefined ? String(request.qualityProfileId) : '',
  );
  const [rootFolderPath, setRootFolderPath] = useState(request.rootFolderPath ?? '');
  const [tags, setTags] = useState(Array.isArray(request.tags) ? request.tags.join(', ') : '');
  const [translate, setTranslate] = useState(Boolean(request.translate));
  const [note, setNote] = useState(request.note ?? '');

  const eligibleInstances = instances.filter((instance) => {
    const allowedTypes = ACQUISITION_MEDIA_TYPES[instance.kind];
    return (
      instance.enabled &&
      Boolean(allowedTypes?.includes(request.mediaType)) &&
      (!instance.isAdult || effectiveAllowAdult)
    );
  });

  const hasPreservedTargetInstance =
    targetInstanceId.length > 0 &&
    !eligibleInstances.some((instance) => instance.id === targetInstanceId);
  const preservedInstance = hasPreservedTargetInstance
    ? (instances.find((instance) => instance.id === targetInstanceId) ?? null)
    : null;

  function handleSubmit(event: FormEvent) {
    event.preventDefault();
    const trimmedTarget = targetInstanceId.trim();
    const trimmedProfile = qualityProfileId.trim();
    const trimmedRoot = rootFolderPath.trim();
    const parsedTags = tags
      .split(',')
      .map((entry) => entry.trim())
      .filter((entry) => entry.length > 0);
    const trimmedNote = note.trim();
    onSave(request.id, {
      targetInstanceId: trimmedTarget.length > 0 ? trimmedTarget : null,
      qualityProfileId:
        trimmedProfile.length === 0
          ? null
          : /^\d+$/.test(trimmedProfile)
            ? Number.parseInt(trimmedProfile, 10)
            : trimmedProfile,
      rootFolderPath: trimmedRoot.length > 0 ? trimmedRoot : null,
      tags: parsedTags,
      translate,
      note: trimmedNote.length > 0 ? trimmedNote : null,
    });
  }

  return (
    <Modal
      open
      title="Edit Request"
      subtitle={request.title}
      onClose={onClose}
      dismissible={!isPending}
      maxWidthClass="max-w-lg"
    >
      <form onSubmit={handleSubmit} className="space-y-4">
        <div className="grid gap-3 sm:grid-cols-2">
          <div className="sm:col-span-2">
            <label
              htmlFor="edit-target-instance"
              className="mb-1 block text-xs font-medium text-slate-300"
            >
              Target Instance
            </label>
            <select
              id="edit-target-instance"
              value={targetInstanceId}
              onChange={(event) => setTargetInstanceId(event.target.value)}
              className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
            >
              <option value="">Default instance</option>
              {hasPreservedTargetInstance ? (
                <option value={targetInstanceId}>
                  {preservedInstance
                    ? `${preservedInstance.name} (${preservedInstance.kind}, unavailable)`
                    : `${targetInstanceId} (unavailable)`}
                </option>
              ) : null}
              {eligibleInstances.map((instance) => (
                <option key={instance.id} value={instance.id}>
                  {instance.name} ({instance.kind})
                </option>
              ))}
            </select>
          </div>

          <div>
            <label
              htmlFor="edit-quality-profile"
              className="mb-1 block text-xs font-medium text-slate-300"
            >
              Quality Profile ID
            </label>
            <input
              id="edit-quality-profile"
              value={qualityProfileId}
              onChange={(event) => setQualityProfileId(event.target.value)}
              placeholder="Default profile"
              className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
            />
          </div>

          <div>
            <label
              htmlFor="edit-root-folder"
              className="mb-1 block text-xs font-medium text-slate-300"
            >
              Root Folder
            </label>
            <input
              id="edit-root-folder"
              value={rootFolderPath}
              onChange={(event) => setRootFolderPath(event.target.value)}
              placeholder="Default root folder"
              className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
            />
          </div>

          <div className="sm:col-span-2">
            <label htmlFor="edit-tags" className="mb-1 block text-xs font-medium text-slate-300">
              Tags
            </label>
            <input
              id="edit-tags"
              value={tags}
              onChange={(event) => setTags(event.target.value)}
              placeholder="vip, remux"
              className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
            />
          </div>

          <div className="sm:col-span-2">
            <label htmlFor="edit-note" className="mb-1 block text-xs font-medium text-slate-300">
              Note
            </label>
            <textarea
              id="edit-note"
              rows={2}
              value={note}
              onChange={(event) => setNote(event.target.value)}
              className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
            />
          </div>

          <label className="inline-flex cursor-pointer items-center gap-2 text-sm text-slate-200 sm:col-span-2">
            <input
              type="checkbox"
              checked={translate}
              onChange={(event) => setTranslate(event.target.checked)}
              className="h-4 w-4 rounded border-slate-600 bg-[#0b0f19] accent-sky-500"
            />
            Request translation (KeigoSub)
          </label>
        </div>

        <div className="flex justify-end gap-2 pt-2">
          <button
            type="button"
            disabled={isPending}
            onClick={onClose}
            className="rounded-xl border border-slate-700 bg-slate-900/70 px-4 py-2 text-xs font-semibold text-slate-200 hover:bg-slate-800 disabled:opacity-50"
          >
            Cancel
          </button>
          <button
            type="submit"
            disabled={isPending}
            className="rounded-xl bg-sky-600 px-4 py-2 text-xs font-semibold text-white hover:bg-sky-500 disabled:opacity-50"
          >
            Save Changes
          </button>
        </div>
      </form>
    </Modal>
  );
}
