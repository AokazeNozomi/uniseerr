// @ts-check
/** @typedef {Record<string,any>} Row */
/** @type {Record<string,string>} */
const queries = {
  discover: `
      query DiscoverMedia(
        $page: Int,
        $perPage: Int,
        $type: MediaType,
        $sort: [MediaSort],
        $isAdult: Boolean,
        $genre: String,
        $season: MediaSeason,
        $seasonYear: Int
      ) {
        Page(page: $page, perPage: $perPage) {
          media(
            type: $type,
            sort: $sort,
            isAdult: $isAdult,
            genre: $genre,
            season: $season,
            seasonYear: $seasonYear
          ) {
    id
    idMal
    type
    siteUrl
    isAdult
    title { romaji english native }
    description(asHtml: false)
    genres
    status
    averageScore
    popularity
    episodes
    chapters
    duration
    seasonYear
    startDate { year month day }
    coverImage { extraLarge large }
    studios(isMain: true) { nodes { name } }
    staff(perPage: 5) { nodes { name { full } } }
          }
        }
      }
`,
  search: `
      query SearchMedia(
        $page: Int,
        $perPage: Int,
        $type: MediaType,
        $search: String,
        $isAdult: Boolean
      ) {
        Page(page: $page, perPage: $perPage) {
          media(
            type: $type,
            search: $search,
            sort: [SEARCH_MATCH],
            isAdult: $isAdult
          ) {
    id
    idMal
    type
    siteUrl
    isAdult
    title { romaji english native }
    description(asHtml: false)
    genres
    status
    averageScore
    popularity
    episodes
    chapters
    duration
    seasonYear
    startDate { year month day }
    coverImage { extraLarge large }
    studios(isMain: true) { nodes { name } }
    staff(perPage: 5) { nodes { name { full } } }
          }
        }
      }
`,
  detail: `
      query GetMedia($id: Int, $type: MediaType) {
        Media(id: $id, type: $type) {
    id
    idMal
    type
    siteUrl
    isAdult
    title { romaji english native }
    description(asHtml: false)
    genres
    status
    averageScore
    popularity
    episodes
    chapters
    duration
    seasonYear
    startDate { year month day }
    coverImage { extraLarge large }
    studios(isMain: true) { nodes { name } }
    staff(perPage: 5) { nodes { name { full } } }
        }
      }
`,
  searchManga: `
    query SearchManga($search: String!, $page: Int!, $perPage: Int!, $isAdult: Boolean) {
      Page(page: $page, perPage: $perPage) {
        media(type: MANGA, search: $search, sort: SEARCH_MATCH, isAdult: $isAdult) {
    id
    isAdult
    siteUrl
    countryOfOrigin
    chapters
    volumes
    description(asHtml: false)
    genres
    startDate { year }
    title { romaji english native }
    coverImage { large extraLarge }
    tags { name }
    staff(perPage: 10) {
      edges {
        role
        node { name { full } }
      }
    }
        }
      }
    }
`,
  mangaById: `
    query MangaById($id: Int!) {
      Media(id: $id, type: MANGA) {
    id
    isAdult
    siteUrl
    countryOfOrigin
    chapters
    volumes
    description(asHtml: false)
    genres
    startDate { year }
    title { romaji english native }
    coverImage { large extraLarge }
    tags { name }
    staff(perPage: 10) {
      edges {
        role
        node { name { full } }
      }
    }
      }
    }
`,
};
/** @param {unknown} v */
function clean(v) {
  return typeof v === "string" ? v.trim() || undefined : undefined;
}
/** @param {string} operation @param {Row} input @returns {Generator<Row,Row,{body:string,status?:number,contentType?:string}>} */
function* provider(operation, input) {
  if (operation === "manifest")
    return {
      id: "anilist",
      name: "AniList",
      version: "1.0.0",
      description:
        "AniList GraphQL anime and manga catalog and metadata provider.",
      apps: ["uniseerr", "inkarr"],
      hosts: ["graphql.anilist.co"],
      covers: ["s4.anilist.co"],
      media: ["manga", "anime"],
      contentRating: "mixed",
      languages: ["en", "ja"],
      rails: [
        {
          id: "trending_anime",
          label: "Trending Anime",
          mediaType: "anime",
          sort: "TRENDING_DESC",
          params: { type: "ANIME", sort: ["TRENDING_DESC"] },
        },
        {
          id: "trending_manga",
          label: "Trending Manga",
          mediaType: "manga",
          sort: "TRENDING_DESC",
          params: { type: "MANGA", sort: ["TRENDING_DESC"] },
        },
        {
          id: "popular_anime",
          label: "Popular Anime",
          mediaType: "anime",
          sort: "POPULARITY_DESC",
          params: { type: "ANIME", sort: ["POPULARITY_DESC"] },
        },
        {
          id: "popular_manga",
          label: "Popular Manga",
          mediaType: "manga",
          sort: "POPULARITY_DESC",
          params: { type: "MANGA", sort: ["POPULARITY_DESC"] },
        },
      ],
      settings: [],
    };
  let effectiveOperation = operation;
  /** @type {Row} */
  let variables = input;
  if (operation === "browse") {
    const rail = clean(input.rail);
    const search = clean(input.search) || clean(input.query);
    /** @type {Row} */
    const next = {
      page: input.page ?? 1,
      perPage: input.perPage ?? input.limit ?? 20,
      type:
        (input.type || input.mediaType)?.toString().toUpperCase() || "ANIME",
    };
    if (input.isAdult != null) next.isAdult = input.isAdult;
    else if (input.allowAdult === false) next.isAdult = false;
    if (input.genre) next.genre = input.genre;
    if (input.season) next.season = input.season;
    if (input.seasonYear !== undefined) next.seasonYear = input.seasonYear;
    if (rail === "trending_anime") {
      next.type = "ANIME";
      next.sort = ["TRENDING_DESC"];
    } else if (rail === "trending_manga") {
      next.type = "MANGA";
      next.sort = ["TRENDING_DESC"];
    } else if (rail === "popular_anime") {
      next.type = "ANIME";
      next.sort = ["POPULARITY_DESC"];
    } else if (rail === "popular_manga") {
      next.type = "MANGA";
      next.sort = ["POPULARITY_DESC"];
    } else if (Array.isArray(input.sort)) {
      next.sort = input.sort;
    } else {
      next.sort = ["POPULARITY_DESC"];
    }
    if (search) {
      effectiveOperation = "search";
      next.search = search;
    } else {
      effectiveOperation = "discover";
    }
    variables = next;
  } else if (
    effectiveOperation === "discover" ||
    effectiveOperation === "search" ||
    effectiveOperation === "searchManga"
  ) {
    /** @type {Row} */
    const next = { ...input };
    if (effectiveOperation === "search" || effectiveOperation === "searchManga") {
      const search = clean(input.search) || clean(input.query);
      if (search) next.search = search;
    }
    if (effectiveOperation === "discover" || effectiveOperation === "search") {
      if (next.type) next.type = String(next.type).toUpperCase();
      else if (input.mediaType)
        next.type = String(input.mediaType).toUpperCase();
    }
    if (next.isAdult == null && input.allowAdult === false) {
      next.isAdult = false;
    }
    if (next.perPage === undefined && input.limit !== undefined) {
      next.perPage = input.limit;
    }
    variables = next;
  } else if (
    effectiveOperation === "detail" ||
    effectiveOperation === "mangaById"
  ) {
    /** @type {Row} */
    const next = { ...input };
    const rawId = next.id;
    let parsedId = null;
    if (
      typeof rawId === "number" &&
      Number.isSafeInteger(rawId) &&
      rawId > 0
    ) {
      parsedId = rawId;
    } else if (typeof rawId === "string" && /^\d+$/.test(rawId.trim())) {
      const candidate = Number(rawId.trim());
      if (Number.isSafeInteger(candidate) && candidate > 0) {
        parsedId = candidate;
      }
    }
    if (parsedId === null) return { items: [] };
    next.id = parsedId;
    if (effectiveOperation === "detail") {
      if (next.type) next.type = String(next.type).toUpperCase();
      else if (input.mediaType)
        next.type = String(input.mediaType).toUpperCase();
    }
    variables = next;
  }
  const query = queries[effectiveOperation];
  if (!query) throw Error("Unknown operation");
  const response = yield {
    host: "graphql.anilist.co",
    method: "POST",
    path: "/",
    body: { query, variables },
  };
  if (
    typeof response.status === "number" &&
    (response.status < 200 || response.status >= 300)
  ) {
    throw Error("GraphQL request failed");
  }
  const { data, errors } = JSON.parse(response.body);
  if (
    effectiveOperation === "mangaById" &&
    /not found/i.test(errors?.[0]?.message)
  )
    return { items: [] };
  if (errors?.length || !data) throw Error("GraphQL failed");
  const items = [];
  for (const m of data.Page?.media ?? [data.Media]) {
    if (!m || !Number.isInteger(m.id)) continue;
    const mediaType =
      effectiveOperation === "searchManga" || effectiveOperation === "mangaById"
        ? "manga"
        : String(variables.type || m.type || "MANGA").toLowerCase();
    const englishTitle = clean(m.title?.english),
      romajiTitle = clean(m.title?.romaji),
      nativeTitle = clean(m.title?.native);
    const title =
      englishTitle || romajiTitle || nativeTitle || "Untitled (" + m.id + ")";
    const studios = (m.studios?.nodes || [])
      .map(/** @param {Row} n */ (n) => clean(n.name))
      .filter(Boolean);
    const staff = (m.staff?.nodes || [])
      .map(/** @param {Row} n */ (n) => clean(n.name?.full))
      .filter(Boolean);
    const authors = new Set(),
      artists = new Set();
    for (const e of m.staff?.edges || []) {
      const name = clean(e.node?.name?.full);
      if (!name) continue;
      if (/art|illust/i.test(e.role)) artists.add(name);
      if (!e.role || /story|author|original creator/i.test(e.role))
        authors.add(name);
    }
    const date = m.startDate;
    const releaseDate = date?.year
      ? [date.year, date.month, date.month ? date.day : null]
          .filter(Boolean)
          .map((v) => String(v).padStart(2, "0"))
          .join("-")
      : m.seasonYear?.toString();
    const tags = new Set(m.genres || []);
    for (const tag of m.tags || []) if (tag?.name) tags.add(tag.name);
    const coverRef =
      clean(m.coverImage?.extraLarge) || clean(m.coverImage?.large);
    items.push({
      providerId: "anilist",
      mediaType,
      externalId: String(m.id),
      title,
      englishTitle,
      romajiTitle,
      nativeTitle,
      subtitle: [romajiTitle, nativeTitle].find((t) => t && t !== title),
      overview: clean(m.description),
      description: clean(m.description)
        ?.replace(/<br\s*\/?>/gi, "\n")
        .replace(/<[^>]*>/g, "")
        .trim(),
      creators: studios.length ? studios : staff,
      authors: [...authors],
      artists: [...artists],
      tags: [...tags],
      isAdult: m.isAdult === true,
      contentRating: m.isAdult ? "adult" : "safe",
      coverRef,
      canonicalUrl: /^https:\/\/anilist\.co\//.test(m.siteUrl)
        ? m.siteUrl
        : "https://anilist.co/" + mediaType + "/" + m.id,
      releaseDate,
      metrics: { averageScore: m.averageScore, popularity: m.popularity },
      unitCount: mediaType === "anime" ? m.episodes : m.chapters,
      status: m.status,
      runtimeMinutes: m.duration,
      externalIds: { anilistId: m.id, malId: m.idMal },
      countryOfOrigin: m.countryOfOrigin,
      chapters: m.chapters,
      volumes: m.volumes,
      startYear: date?.year,
    });
  }
  return { items };
}
