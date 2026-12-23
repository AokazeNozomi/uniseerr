// @ts-check
/** @typedef {Record<string, any>} Row */
/** @typedef {{url:string,body?:string,referer?:string,probe?:boolean,captureCookies?:string,scopeField?:string}} RequestPlan */
/** @typedef {Generator<RequestPlan, Row, {body:string,status:number,archive?:boolean}>} Operation */
const manifest = {
  apps: ["uniseerr", "inkarr", "phonarr"],
  name: "DLsite",
  cookieDomain: "dlsite.com",
  hosts: ["dlsite.com", "cloudfront.net"],
  covers: ["img.dlsite.jp", "media.dlsite.com"],
  media: ["manga", "audio", "anime"],
  capabilities: [
    "identify",
    "browse",
    "search",
    "detail",
    "purchases",
    "download",
  ],
};
const play = "https://play.dlsite.com/";
const www = "https://www.dlsite.com/";
/** @param {string} code */
function site(code) {
  return code.startsWith("BJ")
    ? "books"
    : code.startsWith("VJ")
    ? "pro"
    : "maniax";
}
/** @param {string} type */
function media(type) {
  if (["SOU", "MUS"].includes(type)) return "audio";
  if (["MOV", "ANI"].includes(type)) return "anime";
  if (["MNG", "CG", "ICG", "DOH", "SCM", "WBT", "VCM", "PBC"].includes(type))
    return "manga";
  return "other";
}
/** @param {any} value */
function localized(value) {
  if (typeof value === "string") return value.trim();
  return (
    value?.en_US ||
    value?.ja_JP ||
    Object.values(value || {}).find((v) => typeof v === "string") ||
    ""
  );
}
/** @param {any} value */
function cover(value) {
  const url = String(value || "").replace(/^\/\//, "https://");
  return /^https:\/\/(img\.dlsite\.jp|media\.dlsite\.com)\//i.test(url)
    ? url
    : undefined;
}
/** @param {any[]} groups */
function names(...groups) {
  return [
    ...new Set(
      groups
        .filter(Array.isArray)
        .flat()
        .map((v) => localized(v?.name ?? v))
        .filter(Boolean)
    ),
  ];
}
/** @param {string} operation @param {Row} input @returns {Operation} */
function* provider(operation, input) {
  if (operation === "manifest") return manifest;
  if (operation === "identify")
    return {
      externalId: String(input.name)
        .match(/\b[RBV]J\d{6,8}\b/i)?.[0]
        .toUpperCase(),
    };
  const code = String(input.externalId ?? input.query ?? "")
    .trim()
    .toUpperCase();
  if (operation === "purchases") {
    const sales = yield {
      url: play + "api/v3/content/sales?last=0",
      referer: play,
    };
    if (sales.status !== 200) throw Error("Sales failed");
    const raw = JSON.parse(sales.body);
    /** @type {Map<string,string>} */
    const dates = new Map();
    for (const sale of raw.works ?? raw.sales ?? raw) {
      const id = String(sale.workno ?? sale.product_id ?? sale.id ?? sale)
        .match(/\b[RBV]J\d{6,8}\b/i)?.[0]
        .toUpperCase();
      if (id)
        dates.set(
          id,
          sale.sales_date ??
            sale.bought_date ??
            sale.purchase_date ??
            sale.purchased_at
        );
    }
    const ids = [...dates.keys()];
    const items = [];
    for (let i = 0; i < ids.length; i += 100) {
      const batch = ids.slice(i, i + 100);
      const result = yield {
        url: play + "api/v3/content/works",
        referer: play,
        body: JSON.stringify(batch),
      };
      if (result.status !== 200) throw Error("Works failed");
      const data = JSON.parse(result.body);
      /** @type {Map<string,Row>} */
      const works = new Map();
      for (const work of data.works ?? data) {
        const id = String(
          work.workno ?? work.product_id ?? work.id
        ).toUpperCase();
        if (batch.includes(id)) works.set(id, work);
      }
      for (const id of batch) {
        const w = works.get(id);
        const title = localized(w?.name) || id;
        const circle = localized(w?.maker?.name ?? w?.maker_name);
        if (
          code &&
          ![id, title, circle].some((v) => v.toUpperCase().includes(code))
        )
          continue;
        items.push({
          externalId: id,
          title,
          circle,
          mediaType: media(w?.work_type),
          coverUrl: cover(w?.work_files?.main),
          isAdult:
            ![1, 2].includes(Number(w?.age_category)) ||
            /^R-?18$/i.test(w?.age_category_string),
          purchasedAt: dates.get(id),
        });
      }
    }
    return { items };
  }
  if (!/^[RBV]J\d{6,8}$/.test(code)) return { items: [] };
  if (!["browse", "search", "detail"].includes(operation))
    throw Error("Unsupported operation");
  if (input.page > 1) return { items: [] };
  for (const storefront of [site(code), "home"]) {
    const base = www + storefront;
    const response = yield { url: base + "/api/=/product.json?workno=" + code };
    if (response.status === 404) continue;
    if (response.status !== 200) throw Error("Catalog unavailable");
    const data = JSON.parse(response.body.trim() || "[]");
    const w = Array.isArray(data) ? data[0] : data;
    if (!w || !Object.keys(w).length) continue;
    if (String(w.workno ?? w.product_id ?? code).toUpperCase() !== code)
      throw Error("Unexpected work");
    const adult =
      /^R-?18$/i.test(w.age_category_string) ||
      Number(w.age_category) === 3 ||
      ![1, 2].includes(Number(w.age_category));
    return {
      items: [
        {
          externalId: code,
          title: localized(w.work_name ?? w.title) || code,
          subtitle: w.maker_name ?? w.circle,
          canonicalUrl: base + "/work/=/product_id/" + code + ".html",
          coverRef: cover(w.image_main?.url ?? w.cover_url),
          creators: names(
            w.creaters?.voice_by,
            w.voice_actors,
            w.creaters?.illust_by,
            w.illustrators
          ),
          description: w.intro ?? w.intro_s ?? w.description,
          tags: names(w.genres, w.tags),
          language: "ja",
          releaseDate: w.regist_date ?? w.release_date,
          contentRating: adult ? "adult" : "safe",
          metrics: { workType: w.work_type },
          previewRefs: [],
        },
      ],
    };
  }
  return { items: [] };
}
