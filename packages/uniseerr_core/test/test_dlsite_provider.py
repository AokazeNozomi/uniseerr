"""Stock distribution contract tests. No network or library patches."""
import json
from pathlib import Path
import unittest
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch
from urllib.parse import urlsplit

from curl_cffi import CurlOpt
from dlsite_async import DlsiteAPI
from provider_errors import ProviderError
import dlsite


class CatalogTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        fixture = json.loads(Path(__file__).with_name("fixtures").joinpath("retail.json").read_text())
        self.row = json.loads(fixture["catalog"])[0]
        self.code = fixture["id"]

    def test_ratings_and_identity(self):
        for value, expected in [(1, "safe"), (None, "adult"), (True, "adult"), (4, "adult")]:
            row = dict(self.row, age_category=value)
            self.assertEqual(dlsite.normalize(row, self.code, "home")["contentRating"], expected)
        row = dict(self.row, age_category_string="R-18", work_image="https://example.org/a.jpg")
        item = dlsite.normalize(row, self.code, "home")
        self.assertEqual(item["contentRating"], "adult")
        self.assertIsNone(item["coverRef"])
        with self.assertRaises(ProviderError):
            dlsite.normalize(row, "BJ123456", "books")

    async def test_library_owns_isolated_pinned_sessions(self):
        url = f"https://{dlsite.HOST}/"
        policy = dict(url=url, host=dlsite.HOST, address="1.1.1.1")
        async with DlsiteAPI() as first, DlsiteAPI() as second:
            original = first.session
            dlsite.configure(first, policy, url)
            self.assertIs(first.session, original)
            self.assertIsNot(first.session, second.session)
            self.assertFalse(original.allow_redirects)
            self.assertFalse(original.trust_env)
            self.assertTrue(original.verify)
            self.assertEqual(original.curl_options[CurlOpt.PROXY], b"")
            self.assertEqual(original.curl_options[CurlOpt.MAXFILESIZE_LARGE], dlsite.LIMIT)
            self.assertEqual(original.curl_options[CurlOpt.RESOLVE],
                             [f"{dlsite.HOST}:443:1.1.1.1".encode()])
            for bad in (dict(address="::1"), dict(cookie="sid=test"),
                        dict(host="example.org"), dict(url=url+"unexpected")):
                with self.assertRaises(ProviderError):
                    dlsite.configure(second, {**policy, **bad}, url)

    async def test_unsupported_calls_never_request_network(self):
        async def denied(**kwargs):
            self.fail("unexpected authorization request")
        for op in ("purchases", "login", "download", "transfer"):
            with self.assertRaises(ProviderError):
                await dlsite.invoke(op, {}, denied)
        for query in ("RJ123456/../", "http://example.org/", ""):
            self.assertEqual(await dlsite.invoke("search", {"query": query}, denied), {"items": []})

    async def test_explicit_credentials_only(self):
        async def denied(**kwargs):
            self.fail("unexpected network access")
        for fields in ({}, dict(username="user", password=" "), dict(username="", password="secret")):
            with self.assertRaisesRegex(ProviderError, "credentials"):
                await dlsite.account("login", {}, fields, denied)

    async def test_login_uses_fresh_client_for_verification(self):
        async def permit(url):
            return dict(host=urlsplit(url).hostname, url=url, address="1.1.1.1")
        async with await dlsite.play_client(permit, login=True) as client:
            self.assertEqual(client.session.allow_redirects, "safe")
            self.assertFalse(client.session.trust_env)
            self.assertTrue(client.session.verify)
            self.assertEqual(len(client.session.curl_options[CurlOpt.RESOLVE]), 3)
            client.session.cookies.set("session", "fixture", domain=".dlsite.com", secure=True)
            client.session.cookies.set("unrelated", "excluded", domain="login.dlsite.com")
            exported = dlsite.export_session(client.session.cookies.jar)
        self.assertEqual([entry["name"] for entry in exported], ["session"])
        self.assertEqual(exported[0]["domain"], dlsite.PLAY_HOST)
        async with await dlsite.play_client(permit, cookies=dlsite.restore_session(exported)) as restored:
            self.assertEqual(restored.session.cookies.get("session"), "fixture")
            self.assertEqual(len(restored.session.curl_options[CurlOpt.RESOLVE]), 1)

        first, second = AsyncMock(), AsyncMock()
        first.__aenter__.return_value = first
        second.__aenter__.return_value = second
        for candidate in (first, second):
            candidate.session = SimpleNamespace(curl_options={CurlOpt.HEADERFUNCTION: dlsite.LoginRedirects()}, cookies=SimpleNamespace(jar=dlsite.restore_session(exported)))
        second.get.return_value = SimpleNamespace(status_code=200, json=lambda: {"user": 0})
        fields = dict(username="user", password="  pass  ")
        with patch.object(dlsite, "play_client", side_effect=[first, second]):
            public, private = await dlsite.account("login", {}, fields, permit)
        first.login.assert_awaited_once_with("user", "  pass  ")
        second.get.assert_awaited_once()
        self.assertEqual(public, {"verified": True})
        self.assertEqual(private, exported)
        second.get.return_value = SimpleNamespace(status_code=200, json=lambda: {})
        with patch.object(dlsite, "play_client", side_effect=[first, second]):
            with self.assertRaisesRegex(ProviderError, "session"):
                await dlsite.account("login", {}, fields, permit)

    async def test_redirect_without_login_phrase_requires_restored_play_access(self):
        guard = dlsite.LoginRedirects()
        for line in (b"HTTP/2 200", b"HTTP/2 302", b"location: https://www.dlsite.com",
                     b"HTTP/2 200"):
            guard(line)
        first, second = AsyncMock(), AsyncMock()
        session = [dict(name="sid", value="fixture", domain=dlsite.PLAY_HOST, path="/")]
        for client in (first, second):
            client.__aenter__.return_value = client
            client.session = SimpleNamespace(
                curl_options={CurlOpt.HEADERFUNCTION: guard},
                cookies=SimpleNamespace(jar=dlsite.restore_session(session)),
            )
        first.login.side_effect = dlsite.AuthenticationError("missing phrase")
        fields = dict(username="user", password="fixture")
        second.get.return_value = SimpleNamespace(status_code=200, json=lambda: {"user": 1})
        with patch.object(dlsite, "play_client", side_effect=[first, second]):
            result, cookies = await dlsite.account("login", {}, fields, AsyncMock())
        self.assertEqual(result, {"verified": True})
        self.assertEqual(cookies[0]["name"], "sid")
        first.login.assert_awaited_once_with("user", "fixture")
        self.assertEqual(first.get.await_args_list, [
            unittest.mock.call("https://play.dlsite.com/login/"),
            unittest.mock.call("https://play.dlsite.com/api/authorize",
                               headers={"Referer": "https://play.dlsite.com/"}),
        ])
        second.get.assert_awaited_once_with("https://play.dlsite.com/api/v3/content/count",
                                            params={"last": 0})
        second.get.side_effect = dlsite.RequestException(
            "private", response=SimpleNamespace(headers={}, status_code=401))
        with patch.object(dlsite, "play_client", side_effect=[first, second]):
            with self.assertRaisesRegex(ProviderError, "^session$"):
                await dlsite.account("login", {}, fields, AsyncMock())

    async def test_receiver_checks_scoped_session_without_enumerating_or_exporting(self):
        client = AsyncMock()
        client.__aenter__.return_value = client
        client.get.return_value = SimpleNamespace(status_code=200, json=lambda: {"user": 0})
        entry = dict(name="sid", value="fixture", domain=dlsite.PLAY_HOST, path="/")
        with patch.object(dlsite, "play_client", return_value=client) as create:
            for invalid in (dict(domain=dlsite.HOST), dict(expiresAt=1), dict(path="invalid")):
                with self.assertRaisesRegex(ProviderError, "^session$"):
                    await dlsite.account("verifySession", {}, {"cookies": [{**entry, **invalid}]}, AsyncMock())
            create.assert_not_awaited()
            result = await dlsite.account("verifySession", {}, {"cookies": [entry]}, AsyncMock())
            self.assertEqual(result, ({"verified": True}, None))
            client.get.assert_awaited_once()
            client.purchases.assert_not_called()
            client.get.return_value = SimpleNamespace(status_code=200, json=lambda: {"user": None})
            with self.assertRaisesRegex(ProviderError, "^session$"):
                await dlsite.account("verifySession", {}, {"cookies": [entry]}, AsyncMock())

    async def test_purchase_errors_are_not_empty_libraries(self):
        for status, data in [(302, {}), (200, {}), (200, {"user": False}), (200, {"user": -1})]:
            client = AsyncMock()
            client.get.return_value = SimpleNamespace(status_code=status, json=lambda: data)
            with self.assertRaisesRegex(ProviderError, "session"):
                await dlsite.verify_access(client)
        client.get.return_value.json = lambda: json.loads("unreadable")
        with self.assertRaisesRegex(ProviderError, "^session$"):
            await dlsite.verify_access(client)

    async def test_login_failures_are_classified_without_private_details(self):
        client = AsyncMock()
        client.__aenter__.return_value = client
        guard = dlsite.LoginRedirects()
        client.session = SimpleNamespace(curl_options={CurlOpt.HEADERFUNCTION: guard})
        fields = dict(username="user", password="fixture")
        limited = SimpleNamespace(headers={}, status_code=429)
        for failure, error, expected in (
            (None, dlsite.ScrapingError("private"), "login_form"),
            (None, dlsite.RequestException("private", response=limited), "rate_limited"),
            ("redirect", dlsite.RequestException("private"), "redirect"),
            ("browser", dlsite.RequestException("private"), "browser"),
            (None, dlsite.AuthenticationError("private"), "credentials"),
        ):
            guard.failure = failure
            client.login.side_effect = error
            with patch.object(dlsite, "play_client", return_value=client):
                with self.assertRaisesRegex(ProviderError, f"^{expected}$"):
                    await dlsite.account("login", {}, fields, AsyncMock())
        client.get.assert_not_awaited()

    def test_login_redirects_require_pinned_https_and_no_post_replay(self):
        for code, target, accepted in (
            (302, "/continue", True),
            (302, "https://www.dlsite.com", True),
            (302, "https://play.dlsite.com?continue=1", True),
            (302, "https://www.dlsite.com//continue", True),
            (303, "https://play.dlsite.com/login/", True),
            (302, "https://login.dlsite.com/login", True),
            (307, "/continue", False),
            (308, "/continue", False),
            (302, "https://login.dlsite.com.example.org/", False),
            (302, "https://www.dlsite.com@example.org", False),
            (302, "https://www.dlsite.com:443", False),
            (302, "https://www.dlsite.com\\@example.org", False),
            (302, "https://www.dlsite.com/ bad", False),
            (302, "http://login.dlsite.com/", False),
            (302, "//example.org/", False),
            (302, "/\\example.org/", False),
            (302, "https://play.dlsite.com:444/", False),
        ):
            guard = dlsite.LoginRedirects()
            guard(f"HTTP/2 {code}\r\n".encode())
            line = f"location: {target}\r\n".encode()
            self.assertEqual(guard(line) == len(line), accepted)
            self.assertEqual(guard(line), dlsite.CURL_WRITEFUNC_ERROR)
        guard = dlsite.LoginRedirects()
        self.assertEqual(guard(b"cf-mitigated: challenge\r\n"), dlsite.CURL_WRITEFUNC_ERROR)
        self.assertEqual(guard.failure, "browser")

    async def test_purchases_use_restored_session_and_filter_after_validation(self):
        session = [dict(name="sid", value="fixture", domain=dlsite.PLAY_HOST, path="/")]
        work = SimpleNamespace(product_id=self.code, work_name="Example", circle="Group",
                               work_image="https://example.org/image.jpg",
                               work_type=SimpleNamespace(value="SOU"), age_category=3)

        async def entries():
            yield work, None

        client = AsyncMock()
        client.__aenter__.return_value = client
        client.get.return_value = SimpleNamespace(status_code=200, json=lambda: {"user": 1})
        client.purchases = entries
        with patch.object(dlsite, "play_client", return_value=client) as create:
            result, exported = await dlsite.account("purchases", {"query": "group"},
                                                    {"cookies": session}, AsyncMock())
            self.assertIsNone(exported)
            self.assertTrue(result["items"][0]["isAdult"])
            self.assertEqual(result["items"][0]["mediaType"], "audio")
            self.assertIsNone(result["items"][0]["coverUrl"])
            self.assertEqual(next(iter(create.call_args.kwargs["cookies"])).domain, dlsite.PLAY_HOST)
            self.assertEqual(await dlsite.purchases("MISSING", session, AsyncMock()), {"items": []})
            work.product_id = "invalid"
            with self.assertRaisesRegex(ProviderError, "invalid"):
                await dlsite.purchases("MISSING", session, AsyncMock())

    async def test_library_across_batches_never_returns_partial_results_on_failure(self):
        session = [dict(name="sid", value="fixture", domain=dlsite.PLAY_HOST, path="/")]
        client = AsyncMock()
        client.__aenter__.return_value = client
        count = 0
        client.get.return_value = SimpleNamespace(status_code=200, json=lambda: {"user": count})

        async def entries():
            for index in range(201):
                yield SimpleNamespace(product_id=f"RJ{index:06}", work_name="Title",
                                      work_type=None, circle="Group", work_image=None,
                                      age_category=None), dlsite.datetime(2025, 1, 1)

        async def interrupted():
            async for row in entries():
                yield row
                raise dlsite.RequestException("private")

        with patch.object(dlsite, "play_client", return_value=client):
            self.assertEqual(await dlsite.purchases("", session, AsyncMock()), {"items": []})
            client.purchases.assert_not_called()
            count = 201
            client.purchases = entries
            result = await dlsite.purchases("RJ000200", session, AsyncMock())
            item, = result["items"]
            self.assertEqual(item["purchasedAt"], "2025-01-01T00:00:00")
            self.assertTrue(item["isAdult"])
            client.purchases = interrupted
            with self.assertRaisesRegex(ProviderError, "^upstream$"):
                await dlsite.account("purchases", {}, {"cookies": session}, AsyncMock())

    def test_export_session_prefers_exact_host_cookie_over_parent_domain(self):
        from http.cookiejar import Cookie, CookieJar

        def make_cookie(name, value, domain, path="/"):
            return Cookie(
                version=0, name=name, value=value, port=None, port_specified=False,
                domain=domain, domain_specified=True, domain_initial_dot=domain.startswith("."),
                path=path, path_specified=True, secure=True, expires=None, discard=True,
                comment=None, comment_url=None, rest={}, rfc2109=False,
            )

        jar = CookieJar()
        jar.set_cookie(make_cookie("sid", "exact-value", dlsite.PLAY_HOST))
        jar.set_cookie(make_cookie("sid", "parent-value", ".dlsite.com"))
        exported = dlsite.export_session(jar)
        self.assertEqual(len(exported), 1)
        self.assertEqual(exported[0]["value"], "exact-value")

        jar2 = CookieJar()
        jar2.set_cookie(make_cookie("sid", "parent-first", ".dlsite.com"))
        jar2.set_cookie(make_cookie("sid", "exact-second", dlsite.PLAY_HOST))
        exported2 = dlsite.export_session(jar2)
        self.assertEqual(len(exported2), 1)
        self.assertEqual(exported2[0]["value"], "exact-second")
