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
    query SearchManga($search: String!, $page: Int!, $perPage: Int!) {
      Page(page: $page, perPage: $perPage) {
        media(type: MANGA, search: $search, sort: SEARCH_MATCH) {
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
/** @param {string} operation @param {Row} input @returns {Generator<Row,Row,{body:string}>} */
function* provider(operation, input) {
  if (operation === "manifest")
    return {
      apps: ["uniseerr", "inkarr"],
      name: "AniList",
      covers: ["s4.anilist.co"],
      media: ["manga", "anime"],
    };
  const query = queries[operation];
  if (!query) throw Error("Unknown operation");
  const response = yield { path: "/", body: { query, variables: input } };
  const { data, errors } = JSON.parse(response.body);
  if (operation === "mangaById" && /not found/i.test(errors?.[0]?.message))
    return { items: [] };
  if (errors?.length || !data) throw Error("GraphQL failed");
  const items = [];
  for (const m of data.Page?.media ?? [data.Media]) {
    if (!m || !Number.isInteger(m.id)) continue;
    const mediaType = (input.type || "MANGA").toLowerCase();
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
