"""Original retail archives. Installed only in the two fulfillment applications."""
import asyncio
import base64
from contextlib import asynccontextmanager
from email.utils import parsedate_to_datetime
import json
from pathlib import Path
import re
import time
from typing import Any, AsyncIterator
from urllib.parse import urljoin, urlsplit

from bs4 import BeautifulSoup
from curl_cffi import CurlOpt
from curl_cffi.requests import AsyncSession
from curl_cffi.requests.exceptions import RequestException
from provider_errors import ProviderError

Message = dict[str, Any]
MAX_PAGE = 2 * 1024 * 1024
DELIVERY = "download.dlsite.com"
MAGIC = {b"PK\x03\x04": "zip", b"7z\xbc\xaf\x27\x1c": "7z", b"Rar!\x1a\x07": "rar"}


def origin(url: str) -> str:
    if re.search(r"[\x00-\x20\x7f\\]", url) or len(url) > 8192:
        raise ProviderError("redirect")
    parsed = urlsplit(url)
    if parsed.scheme != "https" or not parsed.hostname or parsed.netloc != parsed.hostname:
        raise ProviderError("redirect")
    return f"https://{parsed.hostname}/"


def delivery_grant(response: Any, source: str, target: str) -> dict[str, str] | None:
    # Only the verified storefront response can issue this one-hop capability.
    # Claims narrow forwarding. The delivery service verifies the signature.
    if origin(target) != f"https://{DELIVERY}/":
        return None
    match = re.search(r"/download/(?:split/)?=/product_id/([RBV]J[0-9]{6,8})(?:[./]|$)",
                      urlsplit(source).path)
    if not match:
        return None
    tokens = [c for c in response.cookies.jar if c.name == "jwt"]
    if not tokens:
        return None
    token = tokens[0]
    if (len(tokens) != 1 or not token.secure or token.domain.lstrip(".") != "dlsite.com"
            or token.path != "/" or token.is_expired() or not token.value
            or len(token.value) > 8192 or not re.fullmatch(r"[\w-]+\.[\w-]+\.[\w-]+", token.value, re.ASCII)):
        raise ProviderError("redirect")
    try:
        claims = json.loads(base64.urlsafe_b64decode(token.value.split(".")[1] + "==="))
    except ValueError:
        raise ProviderError("redirect") from None
    now = time.time()
    if (not isinstance(claims, dict) or claims.get("aud") != match[1]
            or type(claims.get("exp")) not in (int, float) or not now < claims["exp"] <= now + 3900
            or not isinstance(claims.get("file"), str) or not claims["file"].startswith(match[1])
            or claims["file"] not in urlsplit(target).path.split("/")):
        raise ProviderError("redirect")
    return {"jwt": token.value}


def _parse_retry_after(raw: str | None) -> int:
    if raw is None or not raw.strip():
        return 1
    stripped = raw.strip()
    if stripped.isdigit():
        return int(stripped)
    try:
        target = parsedate_to_datetime(stripped)
    except (TypeError, ValueError):
        return 0
    return int(max(1.0, target.timestamp() - time.time()))


@asynccontextmanager
async def response_for(url: str, jar: Any, permit: Any, account: Any,
                       limit: int, hop: int = 0, retry: bool = True,
                       grant: dict[str, str] | None = None) -> AsyncIterator[Any]:
    if hop > 5:
        raise ProviderError("redirect")
    if limit <= 0:
        raise ProviderError("limit")
    base = origin(url)
    host = urlsplit(base).hostname
    pin = account.resolve_pin(host, await permit(url=base), base)
    options = {CurlOpt.RESOLVE: [pin], CurlOpt.PROXY: b"",
               CurlOpt.LOW_SPEED_TIME: 45, CurlOpt.LOW_SPEED_LIMIT: 1,
               CurlOpt.MAXFILESIZE_LARGE: limit}
    delay = 0
    cookies = jar if host == account.HOST else grant if host == DELIVERY else None
    async with AsyncSession(cookies=cookies,
                            trust_env=False, verify=True, allow_redirects=False,
                            curl_options=options, timeout=(20, 3600)) as session:
        async with session.stream("GET", url, accept_encoding="identity",
                                  stream_buffer_chunks=8) as response:
            status = response.status_code
            if response.headers.get("cf-mitigated") == "challenge":
                raise ProviderError("browser")
            if status == 200:
                yield response
                return
            if status in (301, 302, 303, 307, 308):
                locations = response.headers.get_list("location")
                if len(locations) != 1 or not locations[0]:
                    raise ProviderError("redirect")
                source, url = url, urljoin(url, locations[0])
                grant = None
                if urlsplit(url).path.rstrip("/").lower().endswith("/restrictedaccessnotice"):
                    raise ProviderError("unavailable")
                if origin(url) != base:
                    if host == account.HOST and jar is not None:
                        grant = delivery_grant(response, source, url)
                    jar = None
            elif status in (502, 503, 504) and retry:
                delay = _parse_retry_after(response.headers.get("retry-after"))
                if not 1 <= delay <= 15:
                    raise ProviderError("upstream")
            elif status == 429:
                raise ProviderError("rate_limited")
            else:
                if status in (401, 403):
                    raise ProviderError("session" if host == account.HOST else "unavailable")
                raise ProviderError("upstream")
    if delay:
        await asyncio.sleep(delay)
    async with response_for(url, jar, permit, account, limit, hop + 1, retry and not delay, grant) as result:
        yield result


async def page(response: Any) -> BeautifulSoup:
    body = bytearray()
    async for chunk in response.aiter_content():
        if len(body) + len(chunk) > MAX_PAGE:
            raise ProviderError("limit")
        body.extend(chunk)
    return await asyncio.to_thread(BeautifulSoup, bytes(body), "html.parser")


LOSSLESS_MARKER = re.compile(r"(?<![a-z0-9])(?:wav|flac|lossless)(?![a-z0-9])", re.I)


def archive_links(html: BeautifulSoup, url: str, code: str) -> list[str]:
    groups: dict[tuple[str, str], dict[int, str]] = {}
    labels: dict[tuple[str, str], list[str]] = {}
    for anchor in html.select("a[href]"):
        link = urljoin(url, str(anchor["href"]))
        parsed = urlsplit(link)
        path = parsed.path
        if "/download/" not in path or not re.search(r"/product_id/" + code + r"(?:[./]|$)", path):
            continue
        number = re.search(r"/number/(\d{1,3})(?:[./]|$)", path)
        if not number:
            continue
        template = re.sub(r"/number/\d{1,3}(?=[./]|$)", "/number/{n}", path)
        group_key = (parsed.hostname or "", template)
        index = int(number[1])
        parts = groups.setdefault(group_key, {})
        if index in parts and parts[index] != link:
            raise ProviderError("invalid")
        parts[index] = link
        labels.setdefault(group_key, []).append(anchor.get_text(" ", strip=True))
    complete = [
        key for key, parts in groups.items()
        if 1 <= len(parts) <= 100 and sorted(parts) == list(range(1, len(parts) + 1))
    ]
    if not complete:
        raise ProviderError("unavailable")
    if len(complete) > 1:
        lossless = [
            key for key in complete
            if LOSSLESS_MARKER.search(key[1] + " " + " ".join(labels.get(key, [])))
        ]
        if len(lossless) != 1:
            raise ProviderError("unavailable")
        complete = lossless
    chosen = groups[complete[0]]
    return [chosen[i] for i in sorted(chosen)]


def _open_exclusive_binary(target: Path) -> Any:
    return target.open("xb")


async def stream_archive(response: Any, root: Path, index: int, permit: Any,
                         remaining: int, *, target: Path | None = None) -> tuple[str, int] | None:
    total = 0
    header = bytearray()
    handle: Any = None
    output = target
    name: str | None = None
    try:
        async for chunk in response.aiter_content():
            total += len(chunk)
            if total > remaining:
                raise ProviderError("limit")
            if handle is None:
                header.extend(chunk)
                if len(header) < 8:
                    continue
                fmt = next((kind for prefix, kind in MAGIC.items() if header.startswith(prefix)), None)
                if fmt is None:
                    raise ProviderError("invalid")
                if output is None:
                    name = f"original_{index:03}.{fmt}"
                    decision = await permit(names=[name])
                    selected = decision.get("selected") if isinstance(decision, dict) else None
                    if not isinstance(selected, list) or not set(selected) <= {name}:
                        raise ProviderError("invalid")
                    if name not in selected:
                        return None
                    output = root / name
                else:
                    if output.suffix != "." + fmt:
                        raise ProviderError("invalid")
                    name = output.name
                try:
                    handle = await asyncio.to_thread(_open_exclusive_binary, output)
                except OSError:
                    raise ProviderError("invalid") from None
                await asyncio.to_thread(handle.write, header)
            else:
                await asyncio.to_thread(handle.write, chunk)
        if handle is None or name is None:
            raise ProviderError("invalid")
        length = response.headers.get("content-length")
        if length is not None:
            try:
                expected_length = int(length.strip())
            except ValueError:
                raise ProviderError("invalid") from None
            if total != expected_length:
                raise ProviderError("invalid")
        if total < 8:
            raise ProviderError("invalid")
        return name, total
    except BaseException:
        if handle is not None:
            await asyncio.to_thread(handle.close)
            handle = None
            if output is not None:
                await asyncio.to_thread(output.unlink, missing_ok=True)
        raise
    finally:
        if handle is not None:
            await asyncio.to_thread(handle.close)


async def save(response: Any, target: Path, remaining: int) -> int:
    result = await stream_archive(response, target.parent, 1, None, remaining, target=target)
    if result is None:
        raise ProviderError("invalid")
    return result[1]


async def originals(operation: str, data: Message, private: Message, permit: Any,
                    account: Any, media: str) -> Message:
    cookies = private["cookies"]
    play = [c for c in cookies if c["domain"] == account.PLAY_HOST]
    www = [c for c in cookies if c["domain"] == account.HOST]
    jar = account.restore_session(www, account.HOST)
    try:
        if operation == "verifySession":
            await account.account("verifySession", {}, {"cookies": play}, permit)
            async with response_for(f"https://{account.HOST}/home/mypage", jar, permit, account, MAX_PAGE) as response:
                html = await page(response)
                if not html.select_one('a[href*="/logout"]'):
                    raise ProviderError("session")
            return {"verified": True}
        code = data["externalId"].strip().upper()
        if operation != "download" or not account.CODE.fullmatch(code):
            raise ProviderError("invalid")
        owned = await account.purchases(code, play, permit)
        if not any(item["externalId"] == code and item["mediaType"] == media for item in owned["items"]):
            raise ProviderError("unauthorized")
        # The account purchase history offers this route across storefronts.
        url = f"https://{account.HOST}/home/download/=/product_id/{code}.html"
        root, limit = Path(private["directory"]), private["limit"]
        async with response_for(url, jar, permit, account, limit) as response:
            if "text/html" not in response.headers.get("content-type", "").lower():
                saved = await stream_archive(response, root, 1, permit, limit)
                if saved is None:
                    raise ProviderError("invalid")
                return {"sizes": {saved[0]: saved[1]}}
            links = archive_links(await page(response), response.url, code)
        sizes: dict[str, int] = {}
        for index, link in enumerate(links, start=1):
            async with response_for(link, jar, permit, account, limit) as response:
                saved = await stream_archive(response, root, index, permit, limit)
                if saved is not None:
                    sizes[saved[0]] = saved[1]
                    limit -= saved[1]
        if not sizes:
            raise ProviderError("invalid")
        return {"sizes": sizes}
    except RequestException:
        raise ProviderError("upstream") from None
