"""Disposable three-app test. Only synthetic credentials and local TLS."""
import io
from datetime import datetime, timedelta, timezone
import http.server
from pathlib import Path
import secrets
import ssl
import struct
import sys
import threading
import time
import zipfile
import zlib

from cryptography import x509
from cryptography.hazmat.primitives import serialization, hashes
from cryptography.hazmat.primitives.asymmetric import ec

sys.path.insert(0, str(Path(__file__).resolve().parent))
import provider_sync_smoke as apps

request = apps.request
hook = secrets.token_hex(32)
works = {"inkarr": ("manga", "RJ123456"), "phonarr": ("audio", "RJ123457")}
served = []
host = "www.dlsite.com"
pause_transfers = threading.Event()
resume_transfers = threading.Event()


def png(color):
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 1, 1, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(bytes([0, color, 0, 0]))) + chunk(b"IEND", b""))


def archive(code, part):
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as files:
        if code == works["inkarr"][1]:
            files.writestr(f"page-{part}.png", png(part))
        else:
            # Empty PCM container for exercising the lossless import pipeline.
            files.writestr("track.wav", b"RIFF" + struct.pack("<I", 36) + b"WAVEfmt "
                           + struct.pack("<IHHIIHH", 16, 1, 1, 8000, 16000, 2, 16)
                           + b"data\x00\x00\x00\x00")
    return buf.getvalue()


class Retail(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        assert self.headers.get("Cookie") == "store=fixture-value"
        if self.path == "/home/mypage":
            body = b'<a href="/logout">logout</a>'
        elif "RJ123456" in self.path:
            base = "/home/download/=/product_id/RJ123456"
            if self.path.endswith("RJ123456.html"):
                body = b"".join(f'<a href="{base}/number/{i}.html">Part</a>'.encode() for i in (2, 1))
            else:
                part = int(self.path.split("/")[-1].split(".")[0])
                served.append(part)
                body = archive("RJ123456", part)
        elif "RJ123457" in self.path:
            self.send_response(302)
            self.send_header("Location", "/signed")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        elif self.path == "/signed":
            served.append(3)
            body = archive("RJ123457", 1)
        else:
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/zip" if body.startswith(b"PK") else "text/html")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if pause_transfers.is_set() and body.startswith(b"PK"):
            self.wfile.write(body[:8])
            self.wfile.flush()
            assert resume_transfers.wait(40)
            body = body[8:]
        self.wfile.write(body)


def tls():
    key = ec.generate_private_key(ec.SECP256R1())
    name = x509.Name([x509.NameAttribute(x509.NameOID.COMMON_NAME, host)])
    now = datetime.now(timezone.utc)
    cert = (x509.CertificateBuilder().subject_name(name).issuer_name(name)
            .public_key(key.public_key()).serial_number(x509.random_serial_number())
            .not_valid_before(now - timedelta(minutes=5)).not_valid_after(now + timedelta(hours=1))
            .add_extension(x509.SubjectAlternativeName([x509.DNSName(host)]), False)
            .sign(key, hashes.SHA256()))
    Path("/tmp/cert.pem").write_bytes(cert.public_bytes(serialization.Encoding.PEM))
    Path("/tmp/key.pem").write_bytes(key.private_bytes(serialization.Encoding.PEM,
        serialization.PrivateFormat.PKCS8, serialization.NoEncryption()))
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain("/tmp/cert.pem", "/tmp/key.pem")
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 443), Retail)
    server.socket = context.wrap_socket(server.socket, server_side=True)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


def prepare(app, adapter, manifest):
    # Keep production ownership checks, archive discovery and curl streaming.
    # Only this isolated copy substitutes purchase records and TLS endpoints.
    adapter.write_text(adapter.read_text() + """
def resolve_pin(host, grant, url):
    assert grant['host'] == host == HOST
    return (host + ':443:127.0.0.1').encode()

async def purchases(query, cookies, permit):
    assert len(cookies) == 1 and cookies[0]['domain'] == PLAY_HOST
    return {'items':[{'externalId':code,'mediaType':kind,'title':'Fixture','isAdult':False}
        for kind,code in [('audio','RJ123457'),('manga','RJ123456')]]}

async def account(operation, data, private, permit):
    if operation == 'login':
        return {'verified':True}, [dict(name=name,value='fixture-value',domain=domain,
            path='/',secure=True,httpOnly=True) for name,domain in [('play',PLAY_HOST),('store',HOST)]]
    if operation == 'verifySession':
        assert all(c['domain']==PLAY_HOST for c in private['cookies'])
        return {'verified':True},None
    return await purchases('',private['cookies'],permit),None
""")
    module = adapter.parent / "downloads" / adapter.name
    if app == "uniseerr":
        assert not module.exists()
    else:
        module.write_text(module.read_text().replace("verify=True,", "verify='/tmp/cert.pem',"))


def start(app, setup):
    settings = {"ALLOW_ADULT_CONTENT": "true"}
    if app != "uniseerr":
        settings.update(WEBHOOK_URL="http://127.0.0.1:8080/api/v1/webhooks/fulfillment/" + app,
                        WEBHOOK_SECRET=hook, WEBHOOK_INSTANCE_ID=app)
    apps.start(app, prepare=setup, settings=settings)


def configure():
    request("uniseerr", "POST", "/api/v1/auth/setup", apps.admin, 201)
    for app in works:
        request("uniseerr", "POST", "/api/v1/instances", dict(
            id=app, name=app, kind=app, apiKey=apps.key, webhookSecret=hook,
            baseUrl=f"http://127.0.0.1:{apps.ports[app]}"), 201)
    provider, = request("uniseerr", "GET", "/api/v1/users/me/providers")["items"]
    return "/api/v1/users/me/providers/" + provider["id"]


def qualify(account, choices, setup):
    remote = account.replace("/me/", "/1/")
    request("uniseerr", "PUT", account+"/session", {"sync": True})
    for app in choices:
        assert not request(app, "GET", remote+"/session")["downloads"]
        if setup is prepare:
            kind, code = choices[app]
            request("uniseerr", "POST", "/api/v1/requests", dict(providerId=account.split("/")[-1],
                externalId=code, mediaType=kind, title="Read only", isAdult=False,
                targetInstanceId=app), 403)
            assert not request("uniseerr", "GET", "/api/v1/requests")["items"]
        result = request("uniseerr", "PUT", account+"/session", {"downloadInstanceId": app})
        assert any(r["instanceId"] == app and r.get("downloads") for r in result["syncedInstances"]), app
        apps.stop(app)
        start(app, setup)
        assert request(app, "GET", remote+"/session")["downloads"]
        assert not request(app, "GET", remote.replace("/1/", "/2/")+"/session")["downloads"]
    print("Scoped grants, isolation and restart passed", flush=True)
    for app, (kind, code) in choices.items():
        result = request("uniseerr", "POST", "/api/v1/requests", dict(providerId=account.split("/")[-1],
            externalId=code, mediaType=kind, title="Reference", isAdult=setup is not prepare,
            targetInstanceId=app), 201)
        for _ in range(240 if setup is prepare else 1500):
            rows = request("uniseerr", "GET", "/api/v1/requests")["items"]
            row = next(item for item in rows if item["id"] == result["id"])
            if row["status"] in ("failed", "available"):
                break
            time.sleep(1)
        if setup is prepare and row["status"] != "available":
            print("Fixture failed", row.get("stage"), row.get("message"), served, flush=True)
        assert row["status"] == "available", (app, row["status"])
        print(app, "available", flush=True)
    apps.stop("uniseerr")
    start("uniseerr", setup)
    apps.portal_headers.pop("cookie", None)
    request("uniseerr", "POST", "/api/v1/auth/login", apps.admin)
    assert all(item["status"] == "available" for item in request("uniseerr", "GET", "/api/v1/requests")["items"])
    if setup is prepare:
        # A work outside the synthetic library must fail without issuing a GET.
        for app, (kind, _) in choices.items():
            request("uniseerr", "POST", "/api/v1/requests", dict(providerId=account.split("/")[-1],
                externalId="RJ999999", mediaType=kind, title="Unowned", isAdult=False,
                targetInstanceId=app), 201)
        for _ in range(240):
            rows = request("uniseerr", "GET", "/api/v1/requests")["items"]
            if sum(item["status"] == "failed" for item in rows) == len(choices):
                break
            time.sleep(1)
        else:
            raise AssertionError("Missing signed failure updates")
        assert sum(item["status"] == "available" for item in rows) == len(choices)
        for app in choices:
            assert not list(Path("/tmp", app, "data", ".downloads").glob("*"))
        result = request("uniseerr", "PUT", account+"/session", {"sync": True})
        assert all(item["synced"] and item.get("downloads") for item in result["syncedInstances"])
        for app in choices:
            result = request("uniseerr", "PUT", account+"/session", {"downloadInstanceId": app, "downloads": False})
            assert any(item["instanceId"] == app and item["synced"] and not item.get("downloads")
                       for item in result["syncedInstances"])
            status = request(app, "GET", remote+"/session")
            assert status["saved"] and not status["downloads"]
        print("Unowned requests, signed failures, cleanup, preserved sync and explicit downgrade passed", flush=True)
    request("uniseerr", "DELETE", account+"/session", status=204)
    for app in choices:
        assert not request(app, "GET", remote+"/session")["saved"]


if __name__ == "__main__":
    server = tls()
    try:
        for app in apps.roots:
            start(app, prepare)
        account = configure()
        request("uniseerr", "POST", account+"/login", dict(username="fixture",password="test"))
        qualify(account, works, prepare)
        assert served == [1, 2, 3], served
        book, = Path("/tmp/inkarr").rglob("*.cbz")
        with zipfile.ZipFile(book) as cbz:
            assert [cbz.read(n) for n in cbz.namelist() if n.endswith(".png")] == [png(1), png(2)]
        track, = Path("/tmp/phonarr").rglob("*.flac")
        assert track.read_bytes().startswith(b"fLaC")
        print("Original pages, track, signed status, persistence and revocation passed")
    finally:
        server.shutdown()
        for app in list(apps.children):
            apps.stop(app)
