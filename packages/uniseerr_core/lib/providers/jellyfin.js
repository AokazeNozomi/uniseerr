// @ts-check
/** @typedef {Record<string,any>} Row */
/** @param {string} op @param {Row} input @returns {Generator<Row,Row,{data:any,ok?:boolean}>} */
function* provider(op, input) {
  if (op === "manifest") return { apps: ["uniseerr"], name: "jellyfin" };
  if (op === "status") return { value: (yield { path: "/System/Info" }).data };
  if (op !== "library") throw Error("Unsupported operation");
  const query = {
    Recursive: "true",
    Fields: "ProviderIds",
    IncludeItemTypes: input.types.join(","),
    StartIndex: input.start,
    Limit: input.limit,
  };
  const { data } = yield { path: "/Items", query };
  const items = [];
  for (const row of data.Items) {
    if (!row?.Id) continue;
    const ids = Object.fromEntries(
      Object.entries(row.ProviderIds || {})
        .filter(([, v]) => typeof v === "string")
        .map(([k, v]) => [k.toLowerCase(), v.trim()])
    );
    items.push({
      id: row.Id,
      name: row.Name || "",
      type: row.Type || "",
      year: row.ProductionYear,
      ids,
    });
  }
  return { value: items };
}
