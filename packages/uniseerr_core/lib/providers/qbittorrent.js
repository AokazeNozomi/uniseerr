// @ts-check
/** @typedef {Record<string,any>} Row */
/** @param {string} op @param {Row} input @returns {Generator<Row,Row,{body:string}>} */
function* provider(op, input) {
  if (op === "manifest")
    return {
      apps: ["inkarr", "phonarr"],
      name: "qBittorrent",
      capabilities: ["add", "list"],
    };
  if (op === "login")
    return { ok: (yield { path: "/api/v2/auth/login" }).body.trim() === "Ok." };
  if (op === "test")
    return { ok: !!(yield { path: "/api/v2/app/version" }).body.trim() };
  if (op === "add") {
    const response = yield {
      path: "/api/v2/torrents/add",
      form: { urls: input.url, category: input.category },
    };
    if (response.body.trim() === "Fails.") throw Error("Rejected torrent");
    return {};
  }
  if (op !== "list") throw Error("Unsupported operation");
  const response = yield {
    path: "/api/v2/torrents/info",
    query: input.category ? { category: input.category } : {},
  };
  const items = [];
  for (const row of JSON.parse(response.body)) {
    if (typeof row?.hash !== "string") continue;
    items.push({
      hash: row.hash,
      name: row.name || "",
      state: row.state || "unknown",
      category: row.category || "",
      progress: Math.min(100, Math.max(0, (row.progress || 0) * 100)),
      contentPath: row.content_path || "",
      savePath: row.save_path || "",
    });
  }
  return { items };
}
