"""Read-only DLsite extension. Each invocation owns its library clients."""
import json
import re
from typing import Any
from urllib.parse import urlencode, urljoin

from bs4 import BeautifulSoup
from dlsite_async import DlsiteAPI, PlayAPI
from native_http import Message, Permit

PLAY = "https://play.dlsite.com/"
LOGIN = "https://login.dlsite.com/login"
CODE = re.compile(r"\b[RBV]J\d{6,8}\b", re.ASCII)


class Response:
    def __init__(self, value: Any):
        self.value = value

    def json(self) -> Any:
        return self.value


class ProviderSession:
    """Supply dlsite-async with the runtime's pinned curl-cffi session."""
    def __init__(self, request: Permit, storefront: str = "maniax"):
        self.request = request
        self.storefront = storefront

    async def get(self, url: str, **options: Any) -> Response:
        catalog = url.startswith("https://www.dlsite.com/")
        url = url.replace("/maniax/", "/" + self.storefront + "/")
        response = await self.request(url=url + "?" + urlencode(options["params"]),
                                      referer=None if catalog else PLAY)
        if catalog and response["status"] == 404:
            return Response([])
        if response["status"] != 200:
            raise ValueError()
        data = json.loads(response["body"].strip() or "[]")
        if catalog and isinstance(data, dict):
            data = [data] if data else []
        if catalog:
            for row in data:
                if row.get("age_category_string") in ("R18", "R-18") or row.get("age_category") not in (1, 2):
                    row["age_category"] = 3
        if url.split("?")[0].endswith("/sales") and isinstance(data, dict):
            data = data.get("works", data.get("sales"))
        return Response(data)

    async def post(self, url: str, **options: Any) -> Response:
        batch = options["json"]
        response = await self.request(url=url, referer=PLAY, body=json.dumps(batch))
        if response["status"] != 200:
            raise ValueError()
        data = json.loads(response["body"])
        for row in data["works"]:
            if row["workno"] not in batch:
                raise ValueError()
            if row.get("age_category") not in ("all", "all_ages", "r15", "ALL", "ALL_AGES", "R15"):
                row["age_category"] = "R18"
            if row.get("age_category_string") in ("R18", "R-18"):
                row["age_category"] = "R18"
        return Response(data)


class Catalog(DlsiteAPI):
    def __init__(self, request: Permit, storefront: str):
        self.locale = None
        self.http = ProviderSession(request, storefront)

    async def get(self, *args: Any, **kwargs: Any) -> Any:
        return await self.http.get(*args, **kwargs)


class Library(PlayAPI):
    def __init__(self, request: Permit):
        self.locale = "en_US"
        self.http = ProviderSession(request)

    async def get(self, *args: Any, **kwargs: Any) -> Any:
        return await self.http.get(*args, **kwargs)

    async def post(self, *args: Any, **kwargs: Any) -> Any:
        return await self.http.post(*args, **kwargs)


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


async def catalog(code: str, request: Permit) -> Message:
    for site in ({"BJ": "books", "VJ": "pro"}.get(code[:2], "maniax"), "home"):
        works = await Catalog(request, site).product(workno=code)
        if not works:
            continue
        work = works[0]
        if work.product_id != code:
            raise ValueError()
        return {"items": [dict(
            externalId=code, title=work.work_name or code, subtitle=work.maker_name,
            canonicalUrl=f"https://www.dlsite.com/{site}/work/=/product_id/{code}.html",
            coverRef=cover(work.work_image), description=work.intro or work.intro_s,
            creators=list(dict.fromkeys((work.voice_actor or []) + (work.illustration or []))),
            tags=work.genre or [], language="ja", previewRefs=[],
            releaseDate=work.regist_date.isoformat() if work.regist_date else None,
            contentRating="safe" if work.age_category in (1, 2) else "adult",
            metrics={"workType": work.work_type.value if work.work_type else None},
        )]}
    return {"items": []}


async def purchases(query: str, request: Permit) -> Message:
    items = []
    async for work, date in Library(request).purchases():
        circle = work.circle or work.brand or work.maker_name or ""
        if query and not any(query in value.upper() for value in
                             (work.product_id, work.work_name, circle)):
            continue
        items.append(dict(externalId=work.product_id, title=work.work_name,
                          circle=circle, mediaType=media(work.work_type.value if work.work_type else ""),
                          isAdult=work.age_category not in (1, 2), coverUrl=cover(work.work_image),
                          purchasedAt=date.isoformat() if date else None))
    return {"items": items}


def hidden(form: Any) -> dict[str, str]:
    fields = {i["name"]: i.get("value", "") for i in form.select('input[type="hidden"][name]')}
    if not fields.get("_token"):
        raise ValueError()
    return fields


async def login(data: Message, request: Permit) -> Message:
    challenge = data.get("challenge")
    if challenge:
        url = challenge["url"]
        page = await request(url=url, form=challenge["form"], referer=url,
                             secrets={"code": challenge["field"]})
    else:
        first = await request(url=LOGIN + "?user=self")
        start = BeautifulSoup(first["body"], "html.parser").select_one('form:has(input[name="password"])')
        if first["status"] != 200 or not start:
            raise ValueError()
        page = await request(url=LOGIN, form=hidden(start), referer=LOGIN,
                             secrets={"username": "login_id", "password": "password"})
    html = BeautifulSoup(page["body"], "html.parser")
    if page["status"] != 200 or html.select_one('form input[name="password"]'):
        raise ValueError()
    for field in html.select('form input[name]:not([type="hidden"])'):
        if field.get("autocomplete") == "one-time-code" or field["name"] in (
            "code", "otp", "token", "verification_code", "authentication_code", "auth_code",
            "two_factor_code", "security_code", "one_time_code", "otp_code", "one_time_password"
        ):
            if challenge:
                raise ValueError()
            form = field.find_parent("form")
            if form is None:
                raise ValueError()
            return {"challenge": dict(url=urljoin(page.get("url") or LOGIN, str(form.get("action", ""))),
                                      form=hidden(form), field=field["name"])}
    await request(url=PLAY + "login/")
    await request(url=PLAY + "api/authorize", referer=PLAY)
    sales = await request(url=PLAY + "api/v3/content/sales?last=0", referer=PLAY)
    raw = json.loads(sales["body"])
    if isinstance(raw, dict):
        raw = raw.get("works", raw.get("sales"))
    return {"verified": sales["status"] == 200 and isinstance(raw, list)}


async def invoke(operation: str, data: Message, request: Permit) -> Message:
    if operation == "identify":
        match = CODE.search(str(data.get("name", "")).upper())
        return {"externalId": match.group() if match else None}
    if operation == "login":
        return await login(data, request)
    code = str(data.get("externalId") or data.get("query") or "").strip().upper()
    if operation == "purchases":
        return await purchases(code, request)
    if operation not in ("search", "browse", "detail"):
        raise ValueError()
    if not CODE.fullmatch(code) or data.get("page", 1) > 1:
        return {"items": []}
    return await catalog(code, request)
