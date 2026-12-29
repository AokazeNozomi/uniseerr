import type { IssueStatus, IssueType } from './issues';
import type { DiscoverFilter, MediaDomain } from './types';

export const queryKeys = {
  authStatus: ['auth-status'] as const,
  personalApiKeys: ['personal-api-keys'] as const,
  discoverProviders: ['discover-providers'] as const,
  discover: ['discover'] as const,
  discoverRails: (mediaType: DiscoverFilter, railLimit: number) =>
    ['discover', mediaType, railLimit] as const,
  catalogBrowse: ['catalog-browse'] as const,
  catalogBrowsePage: (params: {
    mediaType: DiscoverFilter;
    providerId: string;
    railId: string;
    page: number;
  }) =>
    [
      'catalog-browse',
      params.mediaType,
      params.providerId,
      params.railId,
      params.page,
    ] as const,
  search: ['search'] as const,
  searchPage: (params: {
    query: string;
    mediaType: DiscoverFilter;
    providerId: string;
    page: number;
  }) =>
    [
      'search',
      params.query,
      params.mediaType,
      params.providerId,
      params.page,
    ] as const,
  mediaDetailAll: ['media-detail'] as const,
  mediaDetail: (mediaType: MediaDomain, providerId: string, externalId: string) =>
    ['media-detail', mediaType, providerId, externalId] as const,
  requests: ['requests'] as const,
  requestsPage: (params: { status?: string; query?: string; limit: number; offset: number }) =>
    [
      'requests',
      'page',
      params.status ?? 'all',
      params.query ?? '',
      params.limit,
      params.offset,
    ] as const,
  requestsActiveCount: ['requests', 'active-count'] as const,
  requestOptionsAll: ['request-options'] as const,
  requestOptions: (mediaType: MediaDomain, isAdult: boolean) =>
    ['request-options', mediaType, isAdult] as const,
  issuesAll: ['issues'] as const,
  issues: (filters?: {
    status?: IssueStatus;
    issueType?: IssueType;
    query?: string;
    limit?: number;
    offset?: number;
  }) =>
    [
      'issues',
      filters?.status ?? 'all',
      filters?.issueType ?? 'all',
      filters?.query ?? '',
      filters?.limit ?? 100,
      filters?.offset ?? 0,
    ] as const,
  issueAll: ['issue'] as const,
  issue: (issueId: string) => ['issue', issueId] as const,
  extensions: ['extensions'] as const,
  extensionSettingsAll: ['extension-settings'] as const,
  extensionSettings: (extensionId: string) => ['extension-settings', extensionId] as const,
  adminSettings: ['admin-settings'] as const,
  adminInstances: ['admin-instances'] as const,
  instanceOptionsAll: ['instance-options'] as const,
  instanceOptions: (instanceId: string) => ['instance-options', instanceId] as const,
  adminUsers: ['admin-users'] as const,
  adminOverrideRules: ['admin-override-rules'] as const,
  adminBlocklistAll: ['admin-blocklist'] as const,
  adminBlocklist: (query: string, limit = 100, offset = 0) =>
    ['admin-blocklist', query, limit, offset] as const,
} as const;
