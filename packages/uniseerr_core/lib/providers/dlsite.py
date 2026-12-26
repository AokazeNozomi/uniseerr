"""Retail API only. The installed client owns every connection and cookie."""
from datetime import datetime
from http.cookiejar import Cookie, CookieJar
from ipaddress import ip_address
import json
import re
from typing import Any, Awaitable, Callable

from curl_cffi import CurlOpt
from curl_cffi.curl import CURL_WRITEFUNC_ERROR
from curl_cffi.requests.exceptions import RequestException
from dlsite_async import DlsiteAPI, PlayAPI
from dlsite_async.exceptions import AuthenticationError, ScrapingError
from dlsite_async.work import Work
from provider_errors import ProviderError

Message = dict[str, Any]
Permit = Callable[..., Awaitable[Message]]
CODE = re.compile(r"\b[RBV]J\d{6,8}\b", re.ASCII)
HOST = "www.dlsite.com"
LIMIT = 16 * 1024 * 1024


def resolve_pin(host: str, permit: Message, url: str) -> bytes:
    if permit.get("host") != host or permit.get("url") != url or permit.get("cookie"):
        raise ProviderError("destination")
    address = ip_address(permit["address"])
    if not address.is_global or address.is_multicast or address.is_unspecified:
        raise ProviderError("destination")
    pin = str(address) if address.version == 4 else f"[{address}]"
    return f"{host}:443:{pin}".encode()


def configure(client: DlsiteAPI, permit: Message, url: str) -> None:
    # DlsiteAPI 1.1.0 discards constructor options. Configure its own public
    # curl-cffi session before first use. Never follow an unapproved redirect.
    client.session.trust_env = False
    client.session.allow_redirects = False
    client.session.verify = True
    client.session.timeout = 25
    client.session.curl_options = {
        CurlOpt.RESOLVE: [resolve_pin(HOST, permit, url)],
        CurlOpt.PROXY: b"",
        CurlOpt.MAXFILESIZE_LARGE: LIMIT,
    }


def normalize(row: Message, code: str, site: str) -> Message:
    if row.get("product_id") != code:
        raise ProviderError("identity")
    age = row.get("age_category")
    if (type(age) is not int or age not in (1, 2)
            or row.get("age_category_string") in ("R18", "R-18")):
        row = {**row, "age_category": 3}
    work = Work.from_json(row)
    cover = work.work_image or ""
    if cover.startswith("//"):
        cover = "https:" + cover
    if not re.match(r"^https://(?:img\.dlsite\.jp|media\.dlsite\.com)/", cover):
        cover = ""
    return dict(
        externalId=code, title=work.work_name or code, subtitle=work.maker_name,
        canonicalUrl=f"https://{HOST}/{site}/work/=/product_id/{code}.html",
        coverRef=cover or None, description=work.intro or work.intro_s,
        creators=list(dict.fromkeys((work.voice_actor or []) + (work.illustration or []))),
        tags=work.genre or [], language="ja", previewRefs=[],
        releaseDate=work.regist_date.isoformat() if work.regist_date else None,
        contentRating="safe" if work.age_category in (1, 2) else "adult",
        metrics={"workType": work.work_type.value if work.work_type else None},
    )


async def catalog(code: str, permit: Permit) -> Message:
    # product() fixes the storefront and loses the raw rating string.
    # Use the public get + Work.from_json API to preserve both checks.
    for site in ({"BJ": "books", "VJ": "pro"}.get(code[:2], "maniax"), "home"):
        url = f"https://{HOST}/{site}/api/=/product.json"
        policy = await permit(url=url)
        async with DlsiteAPI() as client:
            configure(client, policy, url)
            body = bytearray()

            def receive(chunk: bytes) -> int:
                if len(body) + len(chunk) > LIMIT:
                    raise ProviderError("limit")
                body.extend(chunk)
                return len(chunk)

            try:
                response = await client.get(url, params={"workno": code}, content_callback=receive)
            except RequestException as error:
                failed = error.response
                if failed is not None and failed.status_code == 404:
                    continue
                if failed is not None and failed.headers.get("cf-mitigated") == "challenge":
                    raise ProviderError("browser") from None
                raise ProviderError("upstream") from None
            if response.status_code != 200:
                raise ProviderError("upstream")
            rows = json.loads(body)
            if rows == [] or rows == {}:
                continue
            if isinstance(rows, dict):
                rows = [rows]
            if not isinstance(rows, list) or len(rows) != 1 or not isinstance(rows[0], dict):
                raise ProviderError("invalid")
            return {"items": [normalize(rows[0], code, site)]}
    return {"items": []}


async def invoke(operation: str, data: Message, permit: Permit) -> Message:
    if operation == "identify":
        match = CODE.search(str(data.get("name", "")).upper())
        return {"externalId": match.group() if match else None}
    if operation not in ("search", "browse", "detail"):
        raise ProviderError("unavailable")
    code = str(data.get("externalId") or data.get("query") or "").strip().upper()
    if not CODE.fullmatch(code) or data.get("page", 1) > 1:
        return {"items": []}
    return await catalog(code, permit)


def media(kind: str) -> str:
    if kind in ("SOU", "MUS"):
        return "audio"
    if kind in ("MOV", "ANI"):
        return "anime"
    if kind in ("MNG", "CG", "ICG", "DOH", "SCM", "WBT", "VCM", "PBC"):
        return "manga"
    return "other"


def cover(value: str | None) -> str | None:
    url = value or ""
    if url.startswith("//"):
        url = "https:" + url
    return url if re.match(r"^https://(?:img\.dlsite\.jp|media\.dlsite\.com)/", url) else None


LOGIN_HOST = "login.dlsite.com"
PLAY_HOST = "play.dlsite.com"


class LoginRedirects:
    """Authorize only GET continuations between the pre-pinned login hosts."""

    # An absolute HTTPS URL can have an empty path. Only relative locations
    # need the double-slash check to prevent switching to another authority.
    location = re.compile(
        rb"(?:https://(?:login|play|www)\.dlsite\.com(?:[/?#][^\x00-\x20\x7f\\]*)?"
        rb"|/(?!/)[^\x00-\x20\x7f\\]*)", re.I
    )

    def __init__(self) -> None:
        self.status = 0
        self.location_seen = False
        self.redirected = False
        self.failure: str | None = None

    def __call__(self, line: bytes) -> int:
        if line.startswith(b"HTTP/"):
            fields = line.split()
            self.redirected = self.redirected or self.location_seen
            self.status = int(fields[1]) if len(fields) > 1 and fields[1].isdigit() else 0
            self.location_seen = False
        elif line.startswith((b" ", b"\t")):
            self.failure = "redirect"
        else:
            name, _, value = line.partition(b":")
            value = value.strip()
            if name.lower() == b"cf-mitigated" and value == b"challenge":
                self.failure = "browser"
            if name.lower() == b"location":
                if (self.location_seen or self.status not in (301, 302, 303)
                        or not self.location.fullmatch(value)):
                    self.failure = "redirect"
                self.location_seen = True
        return CURL_WRITEFUNC_ERROR if self.failure else len(line)


async def play_client(permit: Permit, *, login: bool = False,
                      cookies: CookieJar | None = None) -> PlayAPI:
    pins = []
    for host in ([LOGIN_HOST, PLAY_HOST, HOST] if login else [PLAY_HOST]):
        url = f"https://{host}/"
        pins.append(resolve_pin(host, await permit(url=url), url))
    options: dict[CurlOpt, Any] = {
        CurlOpt.RESOLVE: pins, CurlOpt.PROXY: b"", CurlOpt.MAXFILESIZE_LARGE: LIMIT,
    }
    if login:
        options.update({
            CurlOpt.REDIR_PROTOCOLS_STR: b"https", CurlOpt.POSTREDIR: 0,
            CurlOpt.HEADERFUNCTION: LoginRedirects(),
        })
    return PlayAPI(locale="en_US", cookies=cookies, trust_env=False, verify=True,
                   allow_redirects="safe" if login else False, max_redirects=5,
                   timeout=25, curl_options=options)


def export_session(jar: CookieJar, host: str = PLAY_HOST) -> list[Message]:
    # Restrict even parent-domain cookies to the Play host on restoration.
    # Deduplicate (name, path), preferring host-exact cookies over parent domain.
    deduped: dict[tuple[str, str], tuple[bool, Message]] = {}
    for cookie in jar:
        domain = cookie.domain.lstrip(".").lower()
        exact = domain == host
        if not exact and not (domain == "dlsite.com" and cookie.domain_specified):
            continue
        if cookie.is_expired() or not cookie.value:
            continue
        key = (cookie.name, cookie.path)
        existing = deduped.get(key)
        if existing is not None and existing[0] and not exact:
            continue
        deduped[key] = (
            exact,
            dict(name=cookie.name, value=cookie.value, domain=host,
                 path=cookie.path, secure=True, httpOnly=True,
                 expiresAt=cookie.expires),
        )
    result = [entry for _, entry in deduped.values()]
    if (not result and host == PLAY_HOST) or len(result) > 100:
        raise ProviderError("session")
    return result


def restore_session(entries: list[Message], host: str = PLAY_HOST) -> CookieJar:
    jar = CookieJar()
    for entry in entries:
        if entry["domain"] != host or not entry["path"].startswith("/"):
            raise ProviderError("session")
        expiry = entry.get("expiresAt")
        if isinstance(expiry, str):
            expiry = int(datetime.fromisoformat(expiry).timestamp())
        cookie = Cookie(0, entry["name"], entry["value"], None, False, host,
                        False, False, entry["path"], True, True, expiry,
                        expiry is None, None, None, {"HttpOnly": "True"})
        if not cookie.is_expired():
            jar.set_cookie(cookie)
    if not jar or len(jar) != len(entries):
        raise ProviderError("session")
    return jar


async def verify_access(client: PlayAPI) -> int:
    response = await client.get(f"https://{PLAY_HOST}/api/v3/content/count", params={"last": 0})
    if response.status_code != 200:
        raise ProviderError("session")
    try:
        payload = response.json()
    except ValueError:
        raise ProviderError("session") from None
    count = payload.get("user") if isinstance(payload, dict) else None
    if type(count) is not int or count < 0:
        raise ProviderError("session")
    return count


async def sign_in(client: PlayAPI, username: str, password: str) -> None:
    redirects = client.session.curl_options[CurlOpt.HEADERFUNCTION]
    try:
        await client.login(username, password)
    except AuthenticationError:
        # 1.1.0 checks for a Japanese phrase before it opens Play. A redirect
        # can leave a valid session without that page. Complete only the GETs
        # on this attempt's new client. Never submit the password a second time.
        if redirects.failure or not redirects.redirected or redirects.status != 200:
            raise
        origin = f"https://{PLAY_HOST}/"
        await client.get(origin + "login/")
        await client.get(origin + "api/authorize", headers={"Referer": origin})


async def authenticate(credentials: Message, permit: Permit) -> list[Message]:
    username, password = credentials.get("username"), credentials.get("password")
    if not isinstance(username, str) or not username.strip() or not isinstance(password, str) or not password.strip():
        raise ProviderError("credentials")
    async with await play_client(permit, login=True) as client:
        redirects = client.session.curl_options[CurlOpt.HEADERFUNCTION]
        try:
            await sign_in(client, username, password)
        except ScrapingError:
            raise ProviderError("login_form") from None
        except RequestException:
            if redirects.failure:
                raise ProviderError(redirects.failure) from None
            raise
        cookies = export_session(client.session.cookies.jar)
        storefront = export_session(client.session.cookies.jar, HOST)
    # Successful login alone does not prove Play access or session portability.
    async with await play_client(permit, cookies=restore_session(cookies)) as restored:
        await verify_access(restored)
        return export_session(restored.session.cookies.jar) + storefront


async def purchases(query: str, cookies: list[Message], permit: Permit) -> Message:
    items = []
    async with await play_client(permit, cookies=restore_session(cookies)) as client:
        count = await verify_access(client)
        if count == 0:
            return {"items": []}
        seen: set[str] = set()
        async for work, date in client.purchases():
            if not CODE.fullmatch(work.product_id) or work.product_id in seen:
                raise ProviderError("invalid")
            seen.add(work.product_id)
            circle = work.circle or work.brand or work.maker_name or ""
            if query and not any(query in value.upper() for value in
                                 (work.product_id, work.work_name, circle)):
                continue
            items.append(dict(externalId=work.product_id, title=work.work_name,
                              circle=circle, mediaType=media(work.work_type.value if work.work_type else ""),
                              isAdult=work.age_category not in (1, 2), coverUrl=cover(work.work_image),
                              purchasedAt=date.isoformat() if date else None))
        if not seen:
            raise ProviderError("invalid")
    return {"items": items}


async def account(operation: str, data: Message, private: Message,
                  permit: Permit) -> tuple[Message, list[Message] | None]:
    try:
        if operation == "login":
            session = await authenticate(private, permit)
            return {"verified": True}, session
        if operation == "verifySession":
            async with await play_client(permit, cookies=restore_session(private["cookies"])) as client:
                await verify_access(client)
                return {"verified": True}, None
        if operation == "purchases":
            return await purchases(str(data.get("query") or "").strip().upper(),
                                   private["cookies"], permit), None
        raise ProviderError("unavailable")
    except AuthenticationError:
        # This release cannot distinguish a verification prompt from a rejection.
        raise ProviderError("credentials") from None
    except RequestException as error:
        response = error.response
        if response is not None and response.headers.get("cf-mitigated") == "challenge":
            raise ProviderError("browser") from None
        if response is not None and response.status_code == 429:
            raise ProviderError("rate_limited") from None
        if response is not None and response.status_code in (401, 403):
            raise ProviderError("session") from None
        raise ProviderError("upstream") from None
