// @ts-check
/** @typedef {Record<string, any>} Row */
/** @typedef {{url:string,body?:string,referer?:string,probe?:boolean,captureCookies?:string,scopeField?:string}} RequestPlan */
/** @typedef {Generator<RequestPlan, Row, {body:string,status:number,archive?:boolean}>} Operation */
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
/** @param {string} operation @param {Row} input @returns {Operation} */
function* provider(operation, input) {
  const code = String(input.externalId).trim().toUpperCase();
  if (!/^[RBV]J\d{6,8}$/.test(code)) throw Error("Invalid work code");
  if (operation === "download") {
    const url = www + site(code) + "/download/=/product_id/" + code + ".html";
    const page = yield { url, probe: true };
    if (page.status !== 200) throw Error("Download denied");
    if (page.archive) return { files: [{ url, path: code + ".zip" }] };
    /** @type {{path:string,url:string}[]} */
    const files = [];
    const seen = new Set();
    for (const match of page.body.matchAll(
      /<a\b[^>]*?\bhref\s*=\s*["']([^"']+)["']/gi
    )) {
      const href = match[1].replace(/&amp;/g, "&");
      const link = href.startsWith("/") ? www + href.substring(1) : href;
      if (!/^https:\/\/(?:[\w-]+\.)*dlsite\.com\//i.test(link)) continue;
      const path = link.split(/[?#]/)[0];
      const embedded = path.match(/[RBV]J\d{6,8}/i)?.[0].toUpperCase();
      if ((embedded && embedded !== code) || seen.has(link)) continue;
      const part = Number(path.match(/\/number\/(\d{1,3})(?:\/|$)/i)?.[1]);
      const suffix = path.match(/\.(zip|7z|rar|001)$/i)?.[1];
      if (!suffix && !(part && /\/download\//i.test(path))) continue;
      if (files.length >= 100) throw Error("Too many volumes");
      seen.add(link);
      const name = part ? "part" + part : String(files.length + 1);
      files.push({
        url: link,
        path: code + "_" + name + "." + (suffix || "zip"),
      });
    }
    if (files.length) return { files };
    const token = yield {
      url:
        "https://play.dl.dlsite.com/api/v3/download/sign/cookie?workno=" + code,
      referer: play,
      captureCookies: "cookies",
      scopeField: "url",
    };
    if (token.status !== 200) throw Error("Token denied");
    const base = JSON.parse(token.body).url.replace(/\/?$/, "/");
    const tree = yield { url: base + "ziptree.json", referer: play };
    if (tree.status !== 200) throw Error("Tree unavailable");
    return { files: standardFiles(JSON.parse(tree.body), base) };
  }
  throw Error("Unsupported operation");
}
/** @param {Row} data @param {string} base */
function standardFiles(data, base) {
  /** @type {{path:string,url:string}[]} */
  const files = [];
  let nodes = 0;
  /** @param {string} path @param {Row} entry */
  function add(path, entry) {
    if (
      !entry ||
      entry.crypt ||
      entry.files?.optimized?.crypt ||
      /ebook|epub|webtoon|voicecomic/i.test(entry.type)
    )
      return;
    if (
      !/^[\w.-]+$/.test(entry.hashname || "") ||
      /^\.{1,2}$/.test(entry.hashname)
    )
      return;
    if (
      files.length >= 5000 ||
      path.split(/[\\/]/).some((v) => !v || v === ".." || v === ".")
    )
      throw Error("Invalid file tree");
    files.push({ path, url: base + encodeURIComponent(entry.hashname) });
  }
  /** @param {Row[]} list @param {string} prefix @param {number} depth */
  function walk(list, prefix, depth) {
    if (depth > 32) throw Error("Tree too deep");
    for (const child of list) {
      if (++nodes > 20000) throw Error("Too many entries");
      if (child.type === "folder")
        walk(child.children, prefix + child.name + "/", depth + 1);
      else add(prefix + child.name, data.playfile[child.hashname]);
    }
  }
  if (Array.isArray(data.tree)) walk(data.tree, "", 0);
  else for (const [path, entry] of Object.entries(data)) add(path, entry);
  return files;
}
