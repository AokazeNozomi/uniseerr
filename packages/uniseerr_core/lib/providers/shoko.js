// @ts-check
/** @typedef {Record<string,any>} Row */
/** @param {string} op @param {Row} input @returns {Generator<Row,Row,{data:any,ok?:boolean}>} */
function* provider(op, input) {
  if (op === "manifest") return { apps: ["uniseerr"], name: "shoko" };
  if (op === "status")
    return { value: (yield { path: "/api/v3/User/Current" }).data };
  if (op !== "library") throw Error("Unsupported operation");
  const { data } = yield {
    path: "/api/v3/Series",
    query: { ...input, includeMissing: "false" },
  };
  const items = [];
  /** @param {unknown} value */
  const ids = (value) =>
    Array.isArray(value) ? value.filter(Number.isInteger) : [];
  for (const row of data.List) {
    const key = row?.IDs;
    if (!Number.isInteger(key?.ID)) continue;
    items.push({
      id: key.ID,
      name: row.Name || "",
      anidbId: key.AniDB,
      tvdb: ids(key.TvDB),
      movies: ids(key.TMDB?.Movie),
      shows: ids(key.TMDB?.Show),
      size: row.Size || 0,
    });
  }
  return { value: items };
}
