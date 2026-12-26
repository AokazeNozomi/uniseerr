"""Receiver transfer contracts. No retail network or secret material."""
import asyncio
import base64
from contextlib import asynccontextmanager
import json
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
import time
from unittest.mock import AsyncMock, patch

from bs4 import BeautifulSoup
from provider_errors import ProviderError
import dlsite
from downloads import dlsite as originals


class Body:
    def __init__(self, chunks, length=None):
        self.chunks = chunks
        self.headers = {} if length is None else {"content-length": str(length)}

    async def aiter_content(self):
        for chunk in self.chunks:
            if isinstance(chunk, BaseException):
                raise chunk
            yield chunk


class OriginalTests(unittest.IsolatedAsyncioTestCase):
    def test_only_new_delivery_cookie_for_this_work_and_file(self):
        source = "https://www.dlsite.com/home/download/=/product_id/RJ123456.html"
        target = "https://download.dlsite.com/file/RJ123456.zip"
        def response(**changes):
            claims = {"exp": time.time() + 3600, "file": "RJ123456.zip", "aud": "RJ123456", **changes}
            value = base64.urlsafe_b64encode(json.dumps(claims).encode()).decode().rstrip("=")
            token = SimpleNamespace(name="jwt", value="header." + value + ".signature",
                secure=True, domain=".dlsite.com", path="/", is_expired=lambda: False)
            return SimpleNamespace(cookies=SimpleNamespace(jar=[SimpleNamespace(name="login"), token]))
        reply = response()
        self.assertEqual(originals.delivery_grant(reply, source, target), {"jwt": reply.cookies.jar[1].value})
        self.assertIsNone(originals.delivery_grant(reply, source, target.replace("download.", "other.")))
        for changed in (response(exp=time.time()-10), response(exp=time.time()+86400),
                        response(aud="RJ123457"), response(file="RJ123456.other.zip")):
            with self.assertRaises(ProviderError):
                originals.delivery_grant(changed, source, target)
        reply.cookies.jar[1].secure = False
        with self.assertRaises(ProviderError):
            originals.delivery_grant(reply, source, target)
        reply.cookies.jar.clear()
        self.assertIsNone(originals.delivery_grant(reply, source, target))

    def test_strict_origins(self):
        self.assertEqual(originals.origin("https://example.org/file?opaque"), "https://example.org/")
        for url in ("http://example.org", "https://test@example.org", "https://example.org:444/",
                    "https://example.org/\n", "https://example.org\\@evil.org"):
            with self.assertRaises(ProviderError):
                originals.origin(url)

    def test_parts_are_complete_and_ordered(self):
        base = "https://www.dlsite.com"
        def links(numbers, code="RJ123456"):
            html = "".join(f'<a href="/maniax/download/=/product_id/{code}/number/{n}.html"></a>'
                           for n in numbers)
            return originals.archive_links(BeautifulSoup(html, "html.parser"), base, "RJ123456")
        self.assertTrue(links([2, 1])[0].endswith("1.html"))
        for parts in ([], [2], [1, 3], [0, 1]):
            with self.assertRaises(ProviderError):
                links(parts)
        with self.assertRaises(ProviderError):
            links([1], "RJ123457")

    def test_multi_variant_pages_select_lossless_or_fail_closed(self):
        base = "https://www.dlsite.com"
        unambiguous = (
            '<a href="/maniax/download/=/product_id/RJ123456/format/mp3/number/1.html">MP3 Part 1</a>'
            '<a href="/maniax/download/=/product_id/RJ123456/format/wav/number/1.html">WAV Part 1</a>'
            '<a href="/maniax/download/=/product_id/RJ123456/format/wav/number/2.html">WAV Part 2</a>'
        )
        chosen = originals.archive_links(BeautifulSoup(unambiguous, "html.parser"), base, "RJ123456")
        self.assertEqual(chosen, [
            f"{base}/maniax/download/=/product_id/RJ123456/format/wav/number/1.html",
            f"{base}/maniax/download/=/product_id/RJ123456/format/wav/number/2.html",
        ])
        ambiguous = (
            '<a href="/maniax/download/=/product_id/RJ123456/variant/a/number/1.html">Part 1</a>'
            '<a href="/maniax/download/=/product_id/RJ123456/variant/b/number/1.html">Part 1</a>'
        )
        with self.assertRaisesRegex(ProviderError, "unavailable"):
            originals.archive_links(BeautifulSoup(ambiguous, "html.parser"), base, "RJ123456")
        both_lossless = (
            '<a href="/maniax/download/=/product_id/RJ123456/format/wav/number/1.html">WAV</a>'
            '<a href="/maniax/download/=/product_id/RJ123456/format/flac/number/1.html">FLAC</a>'
        )
        with self.assertRaisesRegex(ProviderError, "unavailable"):
            originals.archive_links(BeautifulSoup(both_lossless, "html.parser"), base, "RJ123456")

    async def test_multipart_non_zip_extensions_and_subset_selection(self):
        rar = b"Rar!\x1a\x07\x00" + b"x" * 9
        seven_z = b"7z\xbc\xaf\x27\x1c\x00\x04" + b"y" * 8
        skipped = b"PK\x03\x04\x00\x00\x00\x00" + b"z" * 8
        html = (
            b'<a href="/home/download/=/product_id/RJ123456/number/1.html">1</a>'
            b'<a href="/home/download/=/product_id/RJ123456/number/2.html">2</a>'
            b'<a href="/home/download/=/product_id/RJ123456/number/3.html">3</a>'
        )
        payloads = {
            "https://store.example.org/home/download/=/product_id/RJ123456.html": (
                "text/html", html
            ),
            "https://store.example.org/home/download/=/product_id/RJ123456/number/1.html": (
                "application/octet-stream", rar
            ),
            "https://store.example.org/home/download/=/product_id/RJ123456/number/2.html": (
                "application/octet-stream", seven_z
            ),
            "https://store.example.org/home/download/=/product_id/RJ123456/number/3.html": (
                "application/octet-stream", skipped
            ),
        }

        @asynccontextmanager
        async def fake_response(url, jar, permit, account, limit):
            content_type, data = payloads[url]
            body = Body([data[:2], data[2:]], length=len(data))
            body.headers["content-type"] = content_type
            body.url = url
            yield body

        account = SimpleNamespace(
            HOST="store.example.org", PLAY_HOST="play.example.org",
            purchases=AsyncMock(return_value={"items": [dict(externalId="RJ123456", mediaType="manga")]}),
            CODE=dlsite.CODE, restore_session=dlsite.restore_session,
        )
        seen_names = []

        async def permit(names):
            seen_names.extend(names)
            return {"selected": [name for name in names if not name.endswith(".zip")]}

        with TemporaryDirectory() as directory, patch.object(originals, "response_for", fake_response):
            cookies = [dict(domain=d, path="/", name="sid", value="ok")
                       for d in (account.HOST, account.PLAY_HOST)]
            result = await originals.originals(
                "download", {"externalId": "RJ123456"},
                dict(cookies=cookies, directory=directory, limit=1024),
                permit, account, "manga",
            )
            self.assertEqual(seen_names, ["original_001.rar", "original_002.7z", "original_003.zip"])
            self.assertEqual(result["sizes"], {"original_001.rar": len(rar), "original_002.7z": len(seven_z)})
            self.assertEqual((Path(directory) / "original_001.rar").read_bytes(), rar)
            self.assertEqual((Path(directory) / "original_002.7z").read_bytes(), seven_z)
            self.assertFalse((Path(directory) / "original_003.zip").exists())

            async def drop_all(names):
                return {"selected": []}

            with self.assertRaisesRegex(ProviderError, "invalid"):
                await originals.originals(
                    "download", {"externalId": "RJ123456"},
                    dict(cookies=cookies, directory=directory, limit=1024),
                    drop_all, account, "manga",
                )

    async def test_stream_cleanup_and_exclusive_output(self):
        with TemporaryDirectory() as directory:
            target = Path(directory) / "file.zip"
            header = b"PK\x03\x04" + bytes(8)
            for body in (Body([]), Body([b"login page"]), Body([header], 25),
                         Body([header, bytes(10)]), Body([header, OSError()]),
                         Body([header, asyncio.CancelledError()])):
                with self.assertRaises((ProviderError, OSError, asyncio.CancelledError)):
                    await originals.save(body, target, 20)
                self.assertFalse(target.exists())
            self.assertEqual(await originals.save(Body([header[:1], header[1:]]), target, 20), len(header))
            with self.assertRaises(ProviderError):
                await originals.save(Body([header]), target, 20)
            self.assertEqual(target.read_bytes(), header)

    async def test_redirect_cannot_send_storefront_credentials(self):
        seen = []
        class Headers(dict):
            def get_list(self, name):
                return ["https://delivery.example.org/file?private"]
        class Session:
            def __init__(self, **kwargs):
                seen.append(kwargs["cookies"])
                self.status_code = 302 if len(seen) == 1 else 200
                self.headers = Headers()
            async def __aenter__(self):
                return self
            async def __aexit__(self, *args):
                pass
            @asynccontextmanager
            async def stream(self, *args, **kwargs):
                yield self
        async def permit(url):
            self.assertNotIn("private", url)
            return dict(host=url.split("/")[2], url=url, address="93.184.216.34")
        with patch.object(originals, "AsyncSession", Session):
            async with originals.response_for("https://www.dlsite.com/", "jar", permit, dlsite, 42):
                pass
        self.assertEqual(seen, ["jar", None])
        with patch.object(originals, "AsyncSession", Session), patch.object(
                Headers, "get_list", return_value=["/home/restrictedAccessNotice"]):
            seen.clear()
            with self.assertRaisesRegex(ProviderError, "unavailable"):
                async with originals.response_for("https://www.dlsite.com/", "jar", permit, dlsite, 42):
                    self.fail("Restriction page must not be followed")
            self.assertEqual(seen, ["jar"])

    async def test_delivery_grant_stops_at_first_redirect(self):
        seen = []
        store = "https://www.dlsite.com/"
        delivery = "https://download.dlsite.com/"
        class Headers(dict):
            def get_list(self, name):
                return [self[name]]
        class Session:
            def __init__(self, **options):
                seen.append(options["cookies"])
                self.status_code = 302 if len(seen) < 3 else 200
                self.headers = Headers(location=delivery + ("file" if len(seen) == 1 else "next"))
            async def __aenter__(self):
                return self
            async def __aexit__(self, *args):
                pass
            @asynccontextmanager
            async def stream(self, *args, **kwargs):
                yield self
        async def permit(url):
            self.assertIn(url, [store, delivery])
            return dict(host=url.split("/")[2], url=url, address="93.184.216.34")
        grant = {"jwt": "synthetic-delivery-only"}
        with patch.object(originals, "AsyncSession", Session), patch.object(
                originals, "delivery_grant", return_value=grant) as issue:
            async with originals.response_for(store, "storefront", permit, dlsite, 4096):
                pass
            issue.assert_called_once()
        self.assertEqual(seen, ["storefront", grant, None])

    async def test_invalid_html_and_oversized_page_are_never_archives(self):
        with self.assertRaisesRegex(ProviderError, "limit"):
            await originals.page(Body([b"x" * originals.MAX_PAGE, b"x"]))
        for html in (b'<input type="password">', b"<html>Access restricted</html>"):
            with self.assertRaisesRegex(ProviderError, "unavailable"):
                originals.archive_links(await originals.page(Body([html])),
                                        "https://www.dlsite.com/", "RJ123456")

    async def test_reject_wrong_owner_or_media_before_transfer(self):
        for items in ([], [{"externalId":"RJ123456", "mediaType":"audio"}]):
            account = SimpleNamespace(HOST="store.example.org", PLAY_HOST="play.example.org",
                purchases=AsyncMock(return_value={"items": items}), CODE=dlsite.CODE,
                restore_session=dlsite.restore_session)
            permit = AsyncMock()
            with self.assertRaises(ProviderError):
                await originals.originals("download", {"externalId":"RJ123456"},
                    {"cookies":[dict(domain=account.HOST, name="sid", value="test", path="/")]},
                    permit, account, "manga")
            permit.assert_not_called()

    async def test_parallel_invocations_do_not_mix_users_or_works(self):
        from tempfile import TemporaryDirectory
        received = []
        async def purchases(code, cookies, permit):
            await asyncio.sleep(0)
            self.assertEqual(cookies[0]["value"], code)
            return {"items": [dict(externalId=code, mediaType="manga")]}
        @asynccontextmanager
        async def response_for(url, jar, permit, account, limit):
            value = next(iter(jar)).value
            self.assertEqual(url, f"https://store.example.org/home/download/=/product_id/{value}.html")
            await asyncio.sleep(0)
            received.append(value)
            yield Body([b"PK\x03\x04" + value.encode()])
        account = SimpleNamespace(HOST="store.example.org", PLAY_HOST="play.example.org",
                                  purchases=purchases, CODE=dlsite.CODE, restore_session=dlsite.restore_session)
        async def download(code):
            async def permit(names):
                return {"selected": names}
            with TemporaryDirectory() as directory:
                cookies = [dict(domain=d, path="/", name="sid", value=code)
                           for d in (account.HOST, account.PLAY_HOST)]
                result = await originals.originals("download", {"externalId":code},
                    dict(cookies=cookies, directory=directory, limit=100), permit, account, "manga")
                name, = result["sizes"]
                self.assertEqual((Path(directory) / name).read_bytes(), b"PK\x03\x04" + code.encode())
        with patch.object(originals, "response_for", response_for):
            await asyncio.gather(download("RJ123456"), download("RJ123457"))
        self.assertEqual(sorted(received), ["RJ123456", "RJ123457"])

    async def test_challenge_rate_limit_denial_and_retry_bounds(self):
        for status, headers, expected, count in (
            (200, {"cf-mitigated":"challenge"}, "browser", 1),
            (429, {}, "rate_limited", 1),
            (403, {}, "session", 1),
            (503, {"retry-after":"500"}, "upstream", 1),
            (503, {"retry-after":"1"}, "upstream", 2),
        ):
            class Session:
                def __init__(self, **kwargs):
                    self.status_code = status
                    self.headers = headers
                async def __aenter__(self):
                    return self
                async def __aexit__(self, *args):
                    pass
                @asynccontextmanager
                async def stream(self, *args, **kwargs):
                    yield self
            permit = AsyncMock(return_value=dict(host=dlsite.HOST, url="https://www.dlsite.com/",
                                                address="93.184.216.34"))
            with patch.object(originals, "AsyncSession", Session), patch.object(asyncio,"sleep",AsyncMock()):
                with self.assertRaisesRegex(ProviderError, expected):
                    async with originals.response_for("https://www.dlsite.com/",None,permit,dlsite,50):
                        self.fail("Unexpected file response")
            self.assertEqual(permit.await_count, count)

    async def test_retry_after_http_date_non_positive_limit_and_bad_content_length(self):
        from email.utils import formatdate

        future_date = formatdate(time.time() + 5, usegmt=True)
        past_date = formatdate(time.time() - 60, usegmt=True)
        self.assertTrue(1 <= originals._parse_retry_after(future_date) <= 15)
        self.assertEqual(originals._parse_retry_after(past_date), 1)
        self.assertEqual(originals._parse_retry_after("soon"), 0)

        with self.assertRaisesRegex(ProviderError, "limit"):
            async with originals.response_for(
                "https://www.dlsite.com/", None, AsyncMock(), dlsite, 0
            ):
                self.fail("Zero limit must be rejected")

        header = b"PK\x03\x04" + bytes(8)
        bad_length = Body([header], length="not-a-number")
        bad_length.headers["content-type"] = "application/zip"
        bad_length.url = "https://www.dlsite.com/file.zip"

        async def permit(names):
            return {"selected": names}

        with TemporaryDirectory() as directory:
            with self.assertRaisesRegex(ProviderError, "invalid"):
                await originals.stream_archive(bad_length, Path(directory), 1, permit, 1024)
            self.assertEqual(list(Path(directory).iterdir()), [])
