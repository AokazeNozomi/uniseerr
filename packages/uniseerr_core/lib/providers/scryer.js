// @ts-check
/** @typedef {Record<string,any>} Row */
/** @param {string} op @param {Row} input @returns {Generator<Row,Row,{data:any,ok?:boolean}>} */
function* provider(op, input) {
  if (op === "manifest") return { apps: ["uniseerr"], name: "Scryer" };
  if (op === "health")
    return { value: (yield { path: "/health", health: true }).ok };
  /** @type {Record<string,string>} */
  const queries = {
    titles: `
      query Titles($facet: MediaFacet) {
        titles(facet: $facet) {
          id
          name
          facet
          monitored
          tvdbId
          tmdbId
          imdbId
          anilistId
          malId
          year
        }
      }
`,
    addTitle: `
      mutation AddTitle($input: AddTitleInput!) {
        addTitle(input: $input) {
          title {
            id
            name
          }
        }
      }
`,
    addTitleAndQueueDownload: `
      mutation AddTitleAndQueueDownload($input: AddTitleInput!) {
        addTitleAndQueueDownload(input: $input) {
          title {
            id
            name
          }
          downloadJobId
        }
      }
`,
  };
  if (!queries[op]) throw Error("Invalid operation");
  const { data } = yield {
    path: "/graphql",
    body: { query: queries[op], variables: input },
  };
  if (data.errors?.length)
    return { error: data.errors[0].message || "GraphQL error" };
  if (!data.data) throw Error("Missing GraphQL data");
  return { value: data.data };
}
