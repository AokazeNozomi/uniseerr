// @ts-check
/** @typedef {Record<string,any>} Row */
/** @param {string} op @param {Row} input @returns {Generator<Row,Row,{data:any,ok?:boolean}>} */
function* provider(op, input) {
  if (op === "manifest") return { apps: ["uniseerr"], name: "sonarr" };
  const resource = "/api/v3/series";
  if (op === "add") {
    const { searchForMissingEpisodes, ...fields } = input;
    const body = { ...fields, addOptions: { searchForMissingEpisodes } };
    return { value: (yield { path: resource, body }).data };
  }
  const path = {
    status: "/api/v3/system/status",
    library: resource,
    roots: "/api/v3/rootfolder",
    profiles: "/api/v3/qualityprofile",
  }[op];
  if (!path) throw Error("Unsupported operation");
  const { data } = yield { path };
  return { value: data };
}
