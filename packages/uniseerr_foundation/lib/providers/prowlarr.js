// @ts-check
/** @typedef {Record<string,any>} Row */
/** @param {string} op @param {Row} input @returns {Generator<Row,Row,{body:string,status:number}>} */
function* provider(op, input) {
  if (op === "manifest")
    return {
      apps: ["inkarr", "phonarr"],
      name: "Prowlarr",
      capabilities: ["search", "grab"],
    };
  if (op === "test")
    return { ok: (yield { path: "/api/v1/system/status" }).status === 200 };
  const path = "/api/v1/search";
  if (op === "grab") {
    yield { path, body: { guid: input.guid, indexerId: input.indexerId } };
    return {};
  }
  if (op !== "search") throw Error("Unsupported operation");
  const response = yield {
    path,
    query: {
      type: "search",
      query: input.query,
      limit: String(input.limit),
      categories: input.categories.map(String),
      indexerIds: input.indexerIds.map(String),
    },
  };
  const items = [];
  for (const row of JSON.parse(response.body)) {
    if (
      typeof row?.guid !== "string" ||
      typeof row.indexerId !== "number" ||
      typeof row.title !== "string"
    )
      continue;
    items.push({
      guid: row.guid,
      indexerId: Math.trunc(row.indexerId),
      indexerName: row.indexer,
      title: row.title,
      sizeBytes: Math.trunc(row.size || 0),
      protocol: row.protocol || "unknown",
      seeders: row.seeders,
      ageDays: row.age,
      downloadUrl: row.downloadUrl,
      infoUrl: row.infoUrl,
    });
  }
  /** @param {Row} r */
  const rank = (r) =>
    input.preferUsenet && /^(usenet|nzb)$/i.test(r.protocol) ? 1 : 0;
  items.sort(
    (a, b) =>
      rank(b) - rank(a) ||
      (b.seeders || 0) - (a.seeders || 0) ||
      b.sizeBytes - a.sizeBytes
  );
  return { items };
}
