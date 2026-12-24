"""Native HTTP for trusted providers. Every hop requires a fresh host permit."""
from pathlib import Path
from urllib.parse import urljoin, urlsplit
from typing import Any, Awaitable, Callable

from curl_cffi import CurlOpt
from curl_cffi.requests import AsyncSession

Message = dict[str, Any]
Permit = Callable[..., Awaitable[Message]]


class ProviderError(Exception):
    pass


class NativeHttp:
    def __init__(self, permit: Permit):
        self.permit = permit

    async def request(self, *, url: str, destination: str | None = None,
                      limit: int = 16 * 1024 * 1024, **plan: Any) -> Message:
        for _ in range(6):
            permit = await self.permit(url=url, **plan)
            if "status" in permit:  # Injected test transport
                return permit
            url = permit["url"]
            parsed = urlsplit(url)
            if (parsed.scheme != "https" or parsed.hostname != permit["host"]
                    or parsed.port not in (443, None) or parsed.username is not None):
                raise ProviderError("destination")
            address = permit["address"]
            if ":" in address:
                address = "[" + address + "]"
            options = {
                CurlOpt.RESOLVE: [f"{parsed.hostname}:443:{address}".encode()],
                CurlOpt.PROXY: b"",
                CurlOpt.LOW_SPEED_LIMIT: 1,
                CurlOpt.LOW_SPEED_TIME: 45,
            }
            headers = {}
            if permit.get("cookie"):
                headers["Cookie"] = permit["cookie"]
            if permit.get("referer"):
                headers["Referer"] = permit["referer"]
            data = permit.get("form")
            if data is not None:
                headers["Origin"] = "https://" + parsed.netloc
            elif "body" in plan:
                headers["Content-Type"] = "application/json"
                data = plan["body"]
            async with AsyncSession(curl_options=options, trust_env=False,
                                    allow_redirects=False, verify=True) as client:
                async with client.stream("POST" if data is not None else "GET", url,
                                         headers=headers, data=data,
                                         timeout=7200 if destination else 35) as response:
                    status = response.status_code
                    if status == 403 and response.headers.get("cf-mitigated") == "challenge":
                        raise ProviderError("browser")
                    if status in (401, 403):
                        raise ProviderError("unauthorized")
                    received = dict(url=url, received=True,
                                    setCookie=", ".join(response.headers.get_list("set-cookie")))
                    if received["setCookie"]:
                        await self.permit(**received)
                    if status in (301, 302, 303, 307, 308):
                        if data is not None and status in (307, 308):
                            raise ProviderError("redirect")
                        url = urljoin(url, response.headers["location"])
                        plan = {k: v for k, v in plan.items()
                                if k in ("captureCookies", "scopeField", "probe")}
                        continue
                    if destination:
                        if status != 200:
                            raise ProviderError("transfer")
                        from downloads.transfer import save
                        return await save(response, Path(destination), limit)
                    if plan.get("probe") and ("content-disposition" in response.headers or
                            "application/" in response.headers.get("content-type", "")):
                        return {"status": status, "archive": True}
                    raw = bytearray()
                    async for chunk in response.aiter_content():
                        if len(raw) + len(chunk) > limit:
                            raise ProviderError("limit")
                        raw.extend(chunk)
                    text = raw.decode("utf-8", "replace")
                    if "captureCookies" in plan:
                        scoped = await self.permit(**received, body=text,
                            captureCookies=plan["captureCookies"], scopeField=plan["scopeField"])
                        text = scoped["body"]
                    if permit.get("cookie") and any(
                        len(value) >= 4 and value in text for value in
                        (pair.partition("=")[2] for pair in permit["cookie"].split("; "))
                    ):
                        raise ProviderError("echo")
                    return {"status": status, "body": text, "url": url}
        raise ProviderError("redirect")
