"""Interrupt two synthetic transfers while their response bodies are open."""
from pathlib import Path
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
import originals_smoke as smoke

apps = smoke.apps
request = apps.request


def run():
    for app in apps.roots:
        smoke.start(app, smoke.prepare)
    account = smoke.configure()
    request("uniseerr", "POST", account + "/login", dict(username="fixture", password="test"))
    ids = {}
    for app in smoke.works:
        request("uniseerr", "PUT", account + "/session", {"downloadInstanceId": app})
    smoke.pause_transfers.set()
    for app, (media, code) in smoke.works.items():
        result = request("uniseerr", "POST", "/api/v1/requests", dict(
            providerId=account.split("/")[-1], externalId=code, mediaType=media,
            title="Interrupted", isAdult=False, targetInstanceId=app), 201)
        ids[app] = result["id"]
    for _ in range(150):
        if all(any(Path("/tmp", app, "data", ".downloads").glob("*/original-*/original_*"))
               for app in ids):
            break
        time.sleep(.1)
    else:
        raise AssertionError("Expected two active downloads")
    request("uniseerr", "POST", f"/api/v1/requests/{ids['inkarr']}/cancel", {})
    request("uniseerr", "DELETE", account + "/session", status=204)
    smoke.resume_transfers.set()
    for _ in range(240):
        rows = request("uniseerr", "GET", "/api/v1/requests")["items"]
        states = {r["id"]: r["status"] for r in rows}
        assert "available" not in states.values()
        if states == {ids["inkarr"]: "cancelled", ids["phonarr"]: "failed"}:
            break
        time.sleep(1)
    else:
        raise AssertionError(states)
    for app in ids:
        assert not list(Path("/tmp", app, "data", ".downloads").glob("*"))
        apps.stop(app)
        smoke.start(app, smoke.prepare)
        assert not request(app, "GET", account.replace("/me/", "/1/") + "/session")["saved"]
    assert not list(Path("/tmp/inkarr").rglob("*.cbz"))
    assert not list(Path("/tmp/phonarr").rglob("*.flac"))
    print("Concurrent transfer cancellation, revocation, cleanup and restart passed")


if __name__ == "__main__":
    server = smoke.tls()
    try:
        run()
    finally:
        smoke.resume_transfers.set()
        for app in list(apps.children):
            apps.stop(app)
        server.shutdown()
