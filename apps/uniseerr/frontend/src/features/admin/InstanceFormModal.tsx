import { useQuery } from '@tanstack/react-query';
import { Modal } from '@uniseerr/arr-ui/primitives';
import { type RefObject } from 'react';
import { ApiError } from '../../core/api/client';
import { getInstanceOptions } from '../../core/api/instances';
import { queryKeys } from '../../core/api/queryKeys';
import type { ServiceInstance } from '../../core/api/types';
import { extractOrigin, InstanceForm, type InstanceFormValues } from './InstanceForm';

export const EMPTY_INSTANCE_FORM: InstanceFormValues = {
  name: '',
  kind: 'radarr',
  baseUrl: '',
  publicUrl: '',
  apiKey: '',
  webhookSecret: '',
  clearApiKey: false,
  clearWebhookSecret: false,
  enabled: true,
  isDefault: false,
  is4k: false,
  isAdult: false,
  defaultRootFolder: '',
  defaultQualityProfileId: '',
  defaultScryerQualityProfileId: '',
  defaultScryerLibraryId: '',
  defaultTags: '',
};

export function formValuesFromInstance(instance: ServiceInstance): InstanceFormValues {
  return {
    name: instance.name,
    kind: instance.kind,
    baseUrl: instance.baseUrl,
    publicUrl: instance.publicUrl ?? '',
    apiKey: '',
    webhookSecret: '',
    clearApiKey: false,
    clearWebhookSecret: false,
    enabled: instance.enabled,
    isDefault: instance.isDefault,
    is4k: instance.is4k ?? false,
    isAdult: instance.isAdult ?? false,
    defaultRootFolder: instance.defaultRootFolder ?? '',
    defaultQualityProfileId:
      instance.defaultQualityProfileId !== undefined ? String(instance.defaultQualityProfileId) : '',
    defaultScryerQualityProfileId: instance.defaultScryerQualityProfileId ?? '',
    defaultScryerLibraryId: instance.defaultScryerLibraryId ?? '',
    defaultTags: (instance.defaultTags ?? []).join(', '),
  };
}

const POSITIVE_INTEGER_PATTERN = /^[1-9]\d*$/;

export function parsePositiveQualityProfileId(raw: string): number | null {
  const trimmed = raw.trim();
  if (!POSITIVE_INTEGER_PATTERN.test(trimmed)) {
    return null;
  }
  const parsed = Number(trimmed);
  return Number.isSafeInteger(parsed) ? parsed : null;
}

export function InstanceFormModal({
  open,
  editing,
  values,
  formError,
  isPending,
  apiKeyInputRef,
  onChange,
  onClearError,
  onValidationError,
  onClose,
  onSubmit,
}: {
  open: boolean;
  editing: ServiceInstance | null;
  values: InstanceFormValues;
  formError: string | null;
  isPending: boolean;
  apiKeyInputRef: RefObject<HTMLInputElement | null>;
  onChange: (patch: Partial<InstanceFormValues>) => void;
  onClearError: () => void;
  onValidationError: (message: string) => void;
  onClose: () => void;
  onSubmit: (target: ServiceInstance | null, snapshot: InstanceFormValues) => void;
}) {
  const optionsQuery = useQuery({
    queryKey: queryKeys.instanceOptions(editing?.id ?? ''),
    enabled: false,
    retry: false,
    queryFn: ({ signal }) => getInstanceOptions(editing!.id, signal),
  });

  const originChanged = Boolean(
    editing &&
      extractOrigin(editing.baseUrl) !== null &&
      extractOrigin(values.baseUrl) !== null &&
      extractOrigin(editing.baseUrl) !== extractOrigin(values.baseUrl),
  );

  const fetchOptionsError = optionsQuery.isError
    ? optionsQuery.error instanceof ApiError
      ? optionsQuery.error.message
      : 'Unable to fetch instance options.'
    : null;

  return (
    <Modal
      open={open}
      title={editing ? `Edit Instance: ${editing.name}` : 'Add Service Instance'}
      onClose={onClose}
      dismissible={!isPending}
      maxWidthClass="max-w-2xl"
    >
      {formError ? (
        <p
          role="alert"
          className="mb-3 rounded-xl border border-rose-500/40 bg-rose-950/30 px-3 py-2 text-xs text-rose-200"
        >
          {formError}
        </p>
      ) : null}
      <InstanceForm
        editing={editing}
        values={values}
        originChanged={originChanged}
        isPending={isPending}
        apiKeyInputRef={apiKeyInputRef}
        fetchedOptions={optionsQuery.data ?? null}
        fetchingOptions={optionsQuery.isFetching}
        fetchOptionsError={fetchOptionsError}
        onFetchOptions={() => {
          if (editing) {
            void optionsQuery.refetch();
          }
        }}
        onChange={(patch) => {
          if ('defaultQualityProfileId' in patch || 'kind' in patch) {
            onClearError();
          }
          onChange(patch);
        }}
        onCancelEdit={onClose}
        onSubmit={() => {
          const supportsNumericQp =
            values.kind === 'radarr' || values.kind === 'sonarr' || values.kind === 'whisparr';
          if (
            supportsNumericQp &&
            values.defaultQualityProfileId.trim().length > 0 &&
            parsePositiveQualityProfileId(values.defaultQualityProfileId) === null
          ) {
            onValidationError('Default Quality Profile ID must be a positive integer.');
            return;
          }
          onClearError();
          onSubmit(editing, values);
        }}
      />
    </Modal>
  );
}
