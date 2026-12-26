import { ArrQueueView } from '@uniseerr/arr-ui';
import { api } from '../api/client';

export function QueueView({ username }: { username?: string | null } = {}) {
  return (
    <ArrQueueView
      username={username}
      subtitle="Track active pipeline jobs, cancel pending requests, and run interactive Prowlarr searches."
      searchDescription="Search configured indexers directly without built-in scrapers."
      searchPlaceholder="Search by work title, circle, or RJ code…"
      grabLabel="Queue"
      getQueue={api.getQueue}
      getRequests={api.getRequests}
      cancelRequest={api.cancelRequest}
      searchReleases={api.searchReleases}
      createRequest={api.createRequest}
    />
  );
}
