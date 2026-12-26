// @ts-check
/** @type {Record<string,(string|number)[]>} */
const routes = {
  status: ["system", "status"],
  browse: ["catalog", "browse"],
  search: ["catalog", "search"],
  detail: ["catalog", 0, 1],
  cover: ["catalog", "cover"],
  releases: ["releases", "search"],
  request: ["requests"],
  progress: ["requests", "status"],
  cancel: ["requests", 0, "cancel"],
  library: ["library"],
  item: ["library", 0],
  action: ["library", 0, "actions"],
};
/** @param {string} operation @param {{args:string[]}} input @returns {Generator<never,object,unknown>} */
function* provider(operation, input) {
  if (operation === "manifest")
    return { apps: ["uniseerr"], name: "Fulfillment v1" };
  const path = routes[operation];
  if (!Array.isArray(path)) throw Error("Unknown operation");
  return {
    segments: [
      "api",
      "v1",
      ...path.map((segment) =>
        typeof segment === "number" ? input.args[segment] : segment
      ),
    ],
  };
}
