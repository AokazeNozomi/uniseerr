import { ArrQueueView } from '@uniseerr/arr-ui';
import { api } from '../api/client';

export function QueueView({ username }: { username?: string | null } = {}) {
  return (
    <ArrQueueView
      username={username}
      subtitle="Track active pipeline jobs, cancel pending requests, and run interactive Prowlarr manga/comics searches."
      searchDescription="Search configured manga, comics, and doujinshi indexers directly without built-in scrapers."
      searchPlaceholder="Search by manga title, author, volume, or RJ code…"
      grabLabel="Grab"
      getQueue={api.getQueue}
      getRequests={api.getRequests}
      cancelRequest={api.cancelRequest}
      searchReleases={api.searchReleases}
      createRequest={api.createRequest}
    />
  );
}
