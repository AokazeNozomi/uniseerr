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
/** @param {string} operation @param {Row} input @returns {Generator<Row,Row,{body:string,status?:number,contentType?:string}>} */
function* provider(operation, input) {
  if (operation === "manifest")
    return {
      id: "tmdb",
      name: "TMDB",
      version: "1.0.0",
      description: "The Movie Database catalog and metadata provider.",
      apps: ["uniseerr"],
      hosts: ["api.themoviedb.org"],
      covers: ["image.tmdb.org"],
      media: ["movie", "tv"],
      contentRating: "mixed",
      languages: ["en-US", "ja-JP", "zh-CN", "ko-KR", "fr-FR", "de-DE", "es-ES"],
      rails: [
        {
          id: "trending_movies",
          label: "Trending Movies",
          mediaType: "movie",
          params: { operation: "trending", mediaType: "movie", timeWindow: "week" },
        },
        {
          id: "trending_tv",
          label: "Trending TV",
          mediaType: "tv",
          params: { operation: "trending", mediaType: "tv", timeWindow: "week" },
        },
        {
          id: "popular_movies",
          label: "Popular Movies",
          mediaType: "movie",
          sort: "popularity.desc",
          params: {
            operation: "discover",
            mediaType: "movie",
            sortBy: "popularity.desc",
          },
        },
        {
          id: "popular_tv",
          label: "Popular TV",
          mediaType: "tv",
          sort: "popularity.desc",
          params: {
            operation: "discover",
            mediaType: "tv",
            sortBy: "popularity.desc",
          },
        },
      ],
      settings: [
        {
          key: "apiKey",
          label: "API Key",
          type: "secret",
          secret: true,
          required: false,
          description: "TMDB v3 API key injected outside JavaScript.",
          inject: {
            kind: "query",
            name: "api_key",
            hosts: ["api.themoviedb.org"],
          },
        },
      ],
    };
  let effectiveOperation = operation;
  let type = input.mediaType;
  let timeWindow = input.timeWindow;
  const { language, page, sortBy, withGenres, allowAdult } = input;
  /** @type {Record<string,string>} */
  const query = { include_adult: String(!!allowAdult) };
  if (language) query.language = language;
  if (page) query.page = String(page);
  if (sortBy) query.sort_by = sortBy;
  if (withGenres != null) query.with_genres = String(withGenres);
  if (effectiveOperation === "browse") {
    const rail = text(input.rail);
    if (rail === "trending_movies") {
      effectiveOperation = "trending";
      type = "movie";
      timeWindow = timeWindow || "week";
    } else if (rail === "trending_tv") {
      effectiveOperation = "trending";
      type = "tv";
      timeWindow = timeWindow || "week";
    } else if (rail === "popular_movies") {
      effectiveOperation = "discover";
      type = "movie";
      if (!query.sort_by) query.sort_by = "popularity.desc";
    } else if (rail === "popular_tv") {
      effectiveOperation = "discover";
      type = "tv";
      if (!query.sort_by) query.sort_by = "popularity.desc";
    } else {
      effectiveOperation = "discover";
      if (type !== "movie" && type !== "tv") type = "movie";
    }
    if (text(input.query)) {
      effectiveOperation = "search";
    }
  }
  let path;
  switch (effectiveOperation) {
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
      if (timeWindow !== "day" && timeWindow !== "week") {
        throw Error("Invalid time window");
      }
      path =
        "/trending/" +
        encodeURIComponent(type) +
        "/" +
        encodeURIComponent(timeWindow);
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
  const response = yield {
    host: "api.themoviedb.org",
    method: "GET",
    path: "/3" + path,
    query,
    credential: "api_key",
  };
  if (
    typeof response.status === "number" &&
    (response.status < 200 || response.status >= 300)
  ) {
    throw Error("TMDB request failed");
  }
  const data = JSON.parse(response.body);
  const items = [];
  const rows =
    effectiveOperation === "detail"
      ? [data]
      : Array.isArray(data?.results)
        ? data.results
        : [];
  for (const row of rows) {
    if (!Number.isInteger(row?.id)) continue;
    const mediaType = row.media_type ?? (type === "all" ? "movie" : type);
    if (!["movie", "tv"].includes(mediaType)) continue;
    const title =
      text(row.title) ||
      text(row.name) ||
      (effectiveOperation === "detail" ? "Untitled (" + row.id + ")" : null);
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
      ...(effectiveOperation === "detail" &&
      mediaType === "tv" &&
      Array.isArray(row.seasons)
        ? {
            seasons: /** @type {Row[]} */ (row.seasons)
              .filter((s) => Number.isInteger(s?.season_number))
              .map((s) => ({
                seasonNumber: s.season_number,
                name: text(s.name) || "Season " + s.season_number,
                episodeCount: Number.isInteger(s.episode_count)
                  ? s.episode_count
                  : 0,
                airDate: text(s.air_date),
              })),
          }
        : {}),
    });
  }
  return { items };
}
