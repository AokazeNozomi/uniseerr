// @ts-check
/** @typedef {Record<string,any>} Row */
/** @param {string} op @param {Row} input @returns {Generator<Row,Row,{data:any,ok?:boolean}>} */
function* provider(op, input) {
  if (op === "manifest") return { apps: ["uniseerr"], name: "komga" };
  if (op === "status")
    return { value: (yield { path: "/api/v2/users/me" }).data };
  if (op !== "library") throw Error("Unsupported operation");
  const { data } = yield { path: "/api/v1/series", query: input };
  const items = [];
  for (const row of data.content) {
    if (!row?.id) continue;
    const links = Object.fromEntries(
      (row.metadata?.links || [])
        .filter(
          /** @param {Row} e */ (e) =>
            typeof e.label === "string" && typeof e.url === "string"
        )
        .map(
          /** @param {Row} e */ (e) => [
            e.label.trim().toLowerCase(),
            e.url.trim(),
          ]
        )
    );
    const tags = (row.metadata?.tags || [])
      .filter(/** @param {any} v */ (v) => typeof v === "string" && v.trim())
      .map(/** @param {string} v */ (v) => v.trim());
    items.push({
      id: row.id,
      name: row.metadata?.title ?? row.name ?? "",
      libraryId: row.libraryId || "",
      oneshot: !!row.oneshot,
      booksCount: row.booksCount || 0,
      links,
      tags,
    });
  }
  return { value: items };
}
