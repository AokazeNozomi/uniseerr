import { apiFetch } from './client';
import type { MediaDomain } from './types';

export type IssueType = 'video' | 'audio' | 'subtitles' | 'other';
export type IssueStatus = 'open' | 'resolved';

export const ISSUE_TYPES: readonly { value: IssueType; label: string }[] = [
  { value: 'video', label: 'Video' },
  { value: 'audio', label: 'Audio' },
  { value: 'subtitles', label: 'Subtitles' },
  { value: 'other', label: 'Other' },
];

export interface MediaIssueComment {
  id: string;
  issueId: string;
  userId?: string;
  username?: string;
  displayName?: string;
  message: string;
  createdAt: string;
}

export interface MediaIssue {
  id: string;
  mediaType: MediaDomain;
  providerId: string;
  externalId: string;
  title: string;
  isAdult: boolean;
  issueType: IssueType;
  status: IssueStatus;
  problemSeason?: number;
  problemEpisode?: number;
  createdByUserId?: string;
  createdByUsername?: string;
  resolvedByUserId?: string;
  resolvedByUsername?: string;
  commentCount: number;
  comments?: MediaIssueComment[];
  createdAt: string;
  updatedAt: string;
  resolvedAt?: string;
}

export interface CreateIssueInput {
  mediaType: MediaDomain;
  providerId: string;
  externalId: string;
  title: string;
  isAdult: boolean;
  issueType: IssueType;
  problemSeason?: number;
  problemEpisode?: number;
  message: string;
}

export function issueTypeLabel(type: IssueType): string {
  switch (type) {
    case 'video':
      return 'Video';
    case 'audio':
      return 'Audio';
    case 'subtitles':
      return 'Subtitles';
    case 'other':
      return 'Other';
  }
}

export function listIssues(
  filters?: { status?: IssueStatus; issueType?: IssueType },
  signal?: AbortSignal,
): Promise<{ items: MediaIssue[] }> {
  const params = new URLSearchParams();
  if (filters?.status) {
    params.set('status', filters.status);
  }
  if (filters?.issueType) {
    params.set('issueType', filters.issueType);
  }
  const suffix = params.toString();
  return apiFetch<{ items: MediaIssue[] }>(suffix ? `/api/v1/issues?${suffix}` : '/api/v1/issues', {
    signal,
  });
}

export function getIssue(issueId: string, signal?: AbortSignal): Promise<MediaIssue> {
  return apiFetch<MediaIssue>(`/api/v1/issues/${encodeURIComponent(issueId)}`, { signal });
}

export function createIssue(input: CreateIssueInput): Promise<MediaIssue> {
  return apiFetch<MediaIssue>('/api/v1/issues', {
    method: 'POST',
    body: JSON.stringify(input),
  });
}

export function addIssueComment(issueId: string, message: string): Promise<MediaIssueComment> {
  return apiFetch<MediaIssueComment>(`/api/v1/issues/${encodeURIComponent(issueId)}/comments`, {
    method: 'POST',
    body: JSON.stringify({ message }),
  });
}

export function updateIssueStatus(issueId: string, status: IssueStatus): Promise<MediaIssue> {
  return apiFetch<MediaIssue>(`/api/v1/issues/${encodeURIComponent(issueId)}/status`, {
    method: 'POST',
    body: JSON.stringify({ status }),
  });
}

export function deleteIssue(issueId: string): Promise<void> {
  return apiFetch<void>(`/api/v1/issues/${encodeURIComponent(issueId)}`, {
    method: 'DELETE',
  });
}
