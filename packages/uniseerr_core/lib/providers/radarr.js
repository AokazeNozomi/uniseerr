// @ts-check
/** @typedef {Record<string,any>} Row */
/** @param {string} op @param {Row} input @returns {Generator<Row,Row,{data:any,ok?:boolean}>} */
function* provider(op, input) {
  if (op === "manifest") return { apps: ["uniseerr"], name: "radarr" };
  const resource = "/api/v3/movie";
  if (op === "add") {
    const { searchForMovie, ...fields } = input;
    const body = { ...fields, addOptions: { searchForMovie } };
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
