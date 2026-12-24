"""Standard purchased files only. Packaged exclusively for fulfillment apps."""
import json
import re
from typing import Any
from urllib.parse import urljoin, urlsplit

from bs4 import BeautifulSoup
from native_http import Message, Permit


def standard_files(data: Message, base: str) -> list[Message]:
    files: list[Message] = []
    count = 0

    def add(path: str, entry: Any) -> None:
        if not entry or entry.get("crypt") or entry.get("files", {}).get("optimized", {}).get("crypt"):
            return
        if re.search("ebook|epub|webtoon|voicecomic", entry.get("type", ""), re.I):
            return
        name = entry.get("hashname", "")
        if not re.fullmatch(r"[\w.-]+", name, re.ASCII) or name in (".", ".."):
            return
        if len(files) >= 5000 or any(part in ("", ".", "..") for part in re.split(r"[/\\]", path)):
            raise ValueError()
        files.append(dict(path=path, url=base + name))

    def walk(children: list[Message], prefix: str, depth: int) -> None:
        nonlocal count
        if depth > 32:
            raise ValueError()
        for child in children:
            count += 1
            if count > 20000:
                raise ValueError()
            path = prefix + child["name"]
            if child["type"] == "folder":
                walk(child["children"], path + "/", depth + 1)
            else:
                add(path, data["playfile"].get(child["hashname"]))

    if isinstance(data.get("tree"), list):
        walk(data["tree"], "", 0)
    else:
        for path, entry in data.items():
            add(path, entry)
    return files


async def invoke(operation: str, data: Message, request: Permit) -> Message:
    code = data["externalId"].strip().upper()
    if operation != "download" or not re.fullmatch(r"[RBV]J[0-9]{6,8}", code):
        raise ValueError()
    site = {"BJ": "books", "VJ": "pro"}.get(code[:2], "maniax")
    url = f"https://www.dlsite.com/{site}/download/=/product_id/{code}.html"
    page = await request(url=url, probe=True)
    if page["status"] != 200:
        raise ValueError()
    if page.get("archive"):
        return {"files": [dict(path=code + ".zip", url=url)]}
    files: list[Message] = []
    seen = set()
    for anchor in BeautifulSoup(page["body"], "html.parser").select("a[href]"):
        link = urljoin(url, str(anchor["href"]))
        if not re.match(r"^https://(?:[\w-]+\.)*dlsite\.com/", link) or link in seen:
            continue
        path = urlsplit(link).path
        embedded = re.search(r"[RBV]J[0-9]{6,8}", path, re.I)
        if embedded and embedded.group().upper() != code:
            continue
        part = re.search(r"/number/(\d{1,3})(?:/|$)", path)
        suffix = re.search(r"\.(zip|7z|rar|001)$", path, re.I)
        if not suffix and not (part and "/download/" in path):
            continue
        if len(files) >= 100:
            raise ValueError()
        seen.add(link)
        name = "part" + part.group(1) if part else str(len(files) + 1)
        files.append(dict(path=f"{code}_{name}." + (suffix.group(1) if suffix else "zip"), url=link))
    if files:
        return {"files": files}
    play = "https://play.dlsite.com/"
    token = await request(url="https://play.dl.dlsite.com/api/v3/download/sign/cookie?workno=" + code,
                          referer=play, captureCookies="cookies", scopeField="url")
    if token["status"] != 200:
        raise ValueError()
    base = json.loads(token["body"])["url"].rstrip("/") + "/"
    tree = await request(url=base + "ziptree.json", referer=play)
    if tree["status"] != 200:
        raise ValueError()
    return {"files": standard_files(json.loads(tree["body"]), base)}
