export function PaginationBar({
  offset,
  limit,
  total,
  itemCount,
  hasMore,
  isFetching,
  onPageChange,
}: {
  offset: number;
  limit: number;
  total: number;
  itemCount: number;
  hasMore: boolean;
  isFetching: boolean;
  onPageChange: (nextPage: number) => void;
}) {
  if (offset <= 0 && !hasMore) {
    return null;
  }

  const page = Math.floor(offset / limit) + 1;
  const totalPages = Math.max(1, Math.ceil(total / limit));
  const rangeStart = itemCount === 0 ? 0 : offset + 1;
  const rangeEnd = offset + itemCount;

  return (
    <nav
      aria-label="Pagination"
      className="flex flex-wrap items-center justify-between gap-3 pt-2"
    >
      <p className="text-xs text-slate-400">
        {itemCount === 0
          ? `0 of ${total}`
          : `Showing ${rangeStart}–${rangeEnd} of ${total}`}
      </p>

      <div className="flex items-center gap-3">
        <button
          type="button"
          disabled={page <= 1 || isFetching}
          onClick={() => onPageChange(page - 1)}
          className="rounded-xl border border-slate-700 bg-[#141c2f] px-4 py-2 text-xs font-medium text-slate-200 transition hover:bg-slate-800 disabled:opacity-40"
        >
          Previous
        </button>
        <span className="text-xs text-slate-400">
          Page {page} of {totalPages}
        </span>
        <button
          type="button"
          disabled={!hasMore || isFetching}
          onClick={() => onPageChange(page + 1)}
          className="rounded-xl border border-slate-700 bg-[#141c2f] px-4 py-2 text-xs font-medium text-slate-200 transition hover:bg-slate-800 disabled:opacity-40"
        >
          Next
        </button>
      </div>
    </nav>
  );
}
