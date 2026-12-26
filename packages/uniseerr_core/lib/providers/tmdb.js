// @ts-check
/** @typedef {Record<string,any>} Row */
/** @param {unknown} value */
function text(value) {
  return typeof value === "string" ? value.trim() || undefined : undefined;
}
/** @param {Row[]} list */
function names(list) {
  return (list || []).map((v) => text(v?.name)).filter(Boolean);
}
/** @param {string} operation @param {Row} input @returns {Generator<Row,Row,{body:string}>} */
function* provider(operation, input) {
  if (operation === "manifest")
    return {
      apps: ["uniseerr"],
      name: "TMDB",
      covers: ["image.tmdb.org"],
      media: ["movie", "tv"],
    };
  const {
    mediaType: type,
    language,
    page,
    sortBy,
    withGenres,
    allowAdult,
  } = input;
  /** @type {Record<string,string>} */
  const query = { include_adult: String(!!allowAdult) };
  if (language) query.language = language;
  if (page) query.page = String(page);
  if (sortBy) query.sort_by = sortBy;
  if (withGenres != null) query.with_genres = String(withGenres);
  let path;
  switch (operation) {
    case "discover":
      if (type !== "movie" && type !== "tv") {
        throw Error("Invalid media type");
      }
      path = "/discover/" + encodeURIComponent(type);
      break;
    case "trending":
      if (type !== "movie" && type !== "tv" && type !== "all") {
        throw Error("Invalid media type");
      }
      if (input.timeWindow !== "day" && input.timeWindow !== "week") {
        throw Error("Invalid time window");
      }
      path =
        "/trending/" +
        encodeURIComponent(type) +
        "/" +
        encodeURIComponent(input.timeWindow);
      break;
    case "search":
      path = "/search/multi";
      query.query = String(input.query ?? "");
      break;
    case "detail":
      if (type !== "movie" && type !== "tv") {
        throw Error("Invalid media type");
      }
      path =
        "/" +
        encodeURIComponent(type) +
        "/" +
        encodeURIComponent(String(input.id ?? ""));
      query.append_to_response = "external_ids,credits";
      break;
    default:
      throw Error("Unknown catalog operation");
  }
  const response = yield { path: "/3" + path, query, credential: "api_key" };
  const data = JSON.parse(response.body);
  const items = [];
  const rows = operation === "detail" ? [data] : Array.isArray(data?.results) ? data.results : [];
  for (const row of rows) {
    if (!Number.isInteger(row?.id)) continue;
    const mediaType = row.media_type ?? (type === "all" ? "movie" : type);
    if (!["movie", "tv"].includes(mediaType)) continue;
    const title =
      text(row.title) ||
      text(row.name) ||
      (operation === "detail" ? "Untitled (" + row.id + ")" : null);
    if (!title) continue;
    const original = text(row.original_title) || text(row.original_name);
    items.push({
      mediaType,
      externalId: String(row.id),
      providerId: "tmdb",
      title,
      subtitle: original !== title ? original : null,
      overview: text(row.overview),
      language: text(row.original_language),
      isAdult: row.adult === true,
      contentRating: row.adult ? "adult" : "safe",
      coverRef: row.poster_path?.startsWith("/")
        ? "https://image.tmdb.org/t/p/w500" + row.poster_path
        : null,
      canonicalUrl: "https://www.themoviedb.org/" + mediaType + "/" + row.id,
      releaseDate: text(row.release_date) || text(row.first_air_date),
      metrics: {
        voteAverage: row.vote_average,
        voteCount: row.vote_count,
        popularity: row.popularity,
      },
      tags: names(row.genres),
      creators: names(row.created_by),
      status: text(row.status),
      runtimeMinutes: row.runtime,
      unitCount: mediaType === "tv" ? row.number_of_episodes : 1,
      externalIds: {
        tmdbId: row.id,
        tvdbId: row.external_ids?.tvdb_id,
        imdbId: row.external_ids?.imdb_id ?? row.imdb_id,
      },
    });
  }
  return { items };
}
