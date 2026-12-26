// @ts-check
/** @typedef {Record<string,any>} Row */
/** @param {string} op @param {Row} input @returns {Generator<Row,Row,{body:string}>} */
function* provider(op, input) {
  if (op === "manifest")
    return {
      apps: ["inkarr", "phonarr"],
      name: "SABnzbd",
      capabilities: ["add", "queue", "history"],
    };
  /** @type {Record<string,string>} */
  const query = { mode: op, output: "json" };
  if (input.category) query.cat = input.category;
  if (input.limit) query.limit = String(input.limit);
  if (op === "addurl") {
    query.name = input.url;
    if (input.name) query.nzbname = input.name;
  }
  const response = yield { path: "/api", query };
  const data = JSON.parse(response.body);
  if (op === "version") return { ok: !!data.version };
  if (op === "addurl") {
    if (data.status === false || !data.nzo_ids?.[0]) throw Error("Add failed");
    return { id: data.nzo_ids[0] };
  }
  const items = [];
  if (!data[op]) throw Error("Invalid listing");
  for (const slot of data[op].slots || []) {
    if (typeof slot?.nzo_id !== "string") continue;
    const history = op === "history";
    const category = (history ? slot.category : slot.cat) || "";
    if (
      input.category &&
      input.category.toLowerCase() !== category.toLowerCase()
    )
      continue;
    const status = slot.status || "unknown";
    items.push({
      id: slot.nzo_id,
      name: (history ? slot.name : slot.filename) || "",
      status,
      category,
      progress: history
        ? status.toLowerCase() === "completed"
          ? 100
          : 0
        : Number(slot.percentage) || 0,
      path: slot.storage || null,
      error: slot.fail_message || null,
    });
  }
  return { items };
}
