"""Offline test of three application binaries. Replace only the retail adapter."""
import http.client
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import time

roots = {"uniseerr": Path("/uniseerr"), "inkarr": Path("/inkarr"), "phonarr": Path("/app")}
ports = {"uniseerr": 8080, "inkarr": 8092, "phonarr": 8090}
children = {}
key = secrets.token_hex(32)
admin = {"username": "tester", "password": secrets.token_hex(24)}
portal_headers = {"origin": "http://127.0.0.1:8080"}

fixture = """
import asyncio
from pathlib import Path
from provider_errors import ProviderError

async def account(operation, data, private, permit):
    if operation == "login":
        return {"verified": True}, [dict(name="sid", value="fixture-value",
            domain=DOMAIN, path="/", secure=True, httpOnly=True)]
    if private["cookies"][0]["value"] != "fixture-value":
        raise ProviderError("session")
    if operation == "verifySession":
        return {"verified": True}, None
    assert operation == "purchases"
    if data.get("query") == "pause":
        Path("/tmp/reading").touch()
        while not Path("/tmp/resume").exists():
            await asyncio.sleep(.05)
    return {"items": [dict(externalId=str(n), mediaType=kind, title="Fixture",
                           isAdult=False) for n, kind in enumerate(("audio", "manga"))]}, None
"""


def request(app, method, path, data=None, status=200):
    headers = portal_headers if app == "uniseerr" else {"x-api-key": key}
    conn = http.client.HTTPConnection("127.0.0.1", ports[app], timeout=45)
    try:
        conn.request(method, path, json.dumps(data) if data is not None else None,
                     {**headers, "content-type": "application/json"})
        response = conn.getresponse()
        raw = response.read()
        assert b"fixture-value" not in raw
        assert response.status == status, (app, method, path, response.status)
        if app == "uniseerr" and response.getheader("set-cookie"):
            portal_headers["cookie"] = response.getheader("set-cookie").split(";")[0]
        return json.loads(raw) if raw else {}
    finally:
        conn.close()


def start(app, *, prepare=None, settings=None):
    root = roots[app]
    config = Path("/tmp") / app
    providers = config / "providers"
    if not providers.exists():
        shutil.copytree(root / "providers", providers)
        manifest, = providers.glob("*.provider.json")
        descriptor = json.loads(manifest.read_text())
        assert descriptor["sessionProtocol"] == "verified-v1"
        assert ("download" in descriptor["capabilities"]) == (app != "uniseerr" and bool(descriptor.get("downloadProtocol")))
        adapter = providers / (manifest.name.split(".")[0] + ".py")
        if prepare is None:
            adapter.write_text("DOMAIN = " + repr(descriptor["cookieDomain"]) + "\n" + fixture)
        else:
            prepare(app, adapter, descriptor)
    env = dict(os.environ, CONFIG_DIR=str(config), DATA_DIR=str(config / "data"),
               STATIC_DIR=str(root / "static"), PORT=str(ports[app]),
               OPENAPI_PATH=str(root / "docs/api/openapi.yaml"),
               PROVIDER_DIRECTORY=str(providers), AUTH_MODE="local")
    if app != "uniseerr":
        env.update(API_KEY=key, MANGA_DIR=str(config / "manga"),
                   ASMR_DIR=str(config / "audio"), DOUJINSHI_DIR=str(config / "books"))
    env.update(settings or {})
    children[app] = subprocess.Popen([str(root / "bin" / app)], cwd=root, env=env,
                                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    for _ in range(200):
        assert children[app].poll() is None, app
        try:
            request(app, "GET", "/healthz")
            return
        except ConnectionError:
            time.sleep(.1)
    raise RuntimeError("Startup failed")


def stop(app):
    child = children.pop(app)
    child.terminate()
    child.wait(timeout=20)


def run():
    assert os.getuid() != 0
    for app in roots:
        start(app)
    request("uniseerr", "POST", "/api/v1/auth/setup", admin, 201)
    provider, = request("uniseerr", "GET", "/api/v1/users/me/providers")["items"]
    assert provider["verifiedSync"]
    account = "/api/v1/users/me/providers/" + provider["id"]
    remote = account.replace("/me/", "/1/")
    receivers = ("inkarr", "phonarr")
    for app in receivers:
        request("uniseerr", "POST", "/api/v1/instances", dict(
            kind=app, name=app, baseUrl=f"http://127.0.0.1:{ports[app]}", apiKey=key), 201)
    result = request("uniseerr", "POST", account + "/login",
                     dict(username="test", password=secrets.token_hex(16)))
    assert result["connected"] and not any(r["synced"] for r in result["syncedInstances"])
    stop("phonarr")
    result = request("uniseerr", "PUT", account + "/session", {"sync": True})
    assert {r["kind"]: r["synced"] for r in result["syncedInstances"]} == {
        "inkarr": True, "phonarr": False}
    start("phonarr")
    result = request("uniseerr", "PUT", account + "/session", {"sync": True})
    assert all(r["synced"] for r in result["syncedInstances"])
    print("Partial sync and retry passed")
    stop("inkarr")
    start("inkarr")
    for app, kind in zip(receivers, ("manga", "audio")):
        item, = request(app, "GET", remote + "/purchases")["items"]
        assert item["mediaType"] == kind
        assert not request(app, "GET", remote.replace("/1/", "/2/") + "/session")["saved"]
    print("Restart, account isolation and media filtering passed")
    stale = request("inkarr", "GET", remote + "/session")
    stop("phonarr")
    with ThreadPoolExecutor(max_workers=1) as pool:
        read = pool.submit(request, "inkarr", "GET", remote + "/purchases?query=pause", status=409)
        try:
            for _ in range(200):
                if Path("/tmp/reading").exists():
                    break
                time.sleep(.05)
            else:
                raise RuntimeError("Receiver did not start reading")
            request("uniseerr", "DELETE", account + "/session", status=204)
        finally:
            Path("/tmp/resume").touch()
        read.result()
    assert request("uniseerr", "GET", account + "/session")["revocationPending"]
    request("inkarr", "PUT", remote + "/session", dict(stale, cookies=[]), 409)
    stop("uniseerr")
    start("uniseerr")
    portal_headers.pop("cookie", None)
    request("uniseerr", "POST", "/api/v1/auth/login", admin)
    assert request("uniseerr", "GET", account + "/session")["revocationPending"]
    start("phonarr")
    request("uniseerr", "DELETE", account + "/session", status=204)
    assert not request("uniseerr", "GET", account + "/session")["revocationPending"]
    for app in receivers:
        assert not request(app, "GET", remote + "/session")["saved"]
    print("Stale read and write rejection and durable revocation retry passed")


if __name__ == "__main__":
    try:
        run()
    finally:
        for name in list(children):
            stop(name)
