"""Transport contract tests using synthetic responses and no external network."""
from contextlib import asynccontextmanager
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from curl_cffi import CurlOpt
from curl_cffi.requests import Headers
from native_http import NativeHttp, ProviderError


class Response:
    def __init__(self, status, chunks=(), **headers):
        self.status_code = status
        self.headers = Headers(headers)
        self.chunks = chunks

    async def aiter_content(self):
        for chunk in self.chunks:
            yield chunk


class NativeTransportTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.calls = []
        self.responses = []

        @asynccontextmanager
        async def stream(method, url, **kwargs):
            self.calls.append((method, url, kwargs))
            yield self.responses.pop(0)

        mock = patch("native_http.AsyncSession")
        self.session = mock.start()
        self.addCleanup(mock.stop)
        self.session.return_value.__aenter__.return_value.stream = stream

        async def permit(url, **kwargs):
            if url.startswith("https://example.org/"):
                return dict(host="example.org", url=url, address="192.0.2.1",
                            cookie="sid=first", form=kwargs.get("form"))
            if url.startswith("https://example.net/"):
                return dict(host="example.net", url=url, address="192.0.2.2")
            raise PermissionError()

        self.network = NativeHttp(permit)

    async def test_redirect_requires_new_pin_and_drops_credentials(self):
        self.responses = [Response(303, location="https://example.net/"), Response(200, [b"ok"])]
        result = await self.network.request(url="https://example.org/", form={"field": "value"})
        self.assertEqual(result["body"], "ok")
        self.assertEqual([row[0] for row in self.calls], ["POST", "GET"])
        self.assertEqual(self.calls[1][2]["headers"], {})
        self.assertIsNone(self.calls[1][2]["data"])
        for call, pin in zip(self.session.call_args_list,
                             [b"example.org:443:192.0.2.1", b"example.net:443:192.0.2.2"]):
            self.assertEqual(call.kwargs["curl_options"][CurlOpt.RESOLVE], [pin])
            self.assertTrue(call.kwargs["verify"])
            self.assertFalse(call.kwargs["allow_redirects"])
            self.assertFalse(call.kwargs["trust_env"])

    async def test_rejected_redirect_never_connects(self):
        self.responses = [Response(302, location="https://blocked.invalid/")]
        with self.assertRaises(PermissionError):
            await self.network.request(url="https://example.org/")
        self.assertEqual(len(self.calls), 1)

    async def test_challenge_and_size_limits(self):
        self.responses = [Response(403, **{"cf-mitigated": "challenge"}), Response(200, [b"abc"])]
        for error in ("browser", "limit"):
            with self.assertRaisesRegex(ProviderError, error):
                await self.network.request(url="https://example.org/", limit=2)

    async def test_transfer_cleanup_and_exclusive_creation(self):
        with TemporaryDirectory() as directory:
            path = Path(directory) / "example"
            self.responses = [Response(200, [b"ab", b"cd"]) for _ in range(3)]
            with self.assertRaisesRegex(ProviderError, "limit"):
                await self.network.request(url="https://example.org/", destination=str(path), limit=3)
            self.assertFalse(path.exists())
            await self.network.request(url="https://example.org/", destination=str(path), limit=4)
            with self.assertRaises(FileExistsError):
                await self.network.request(url="https://example.org/", destination=str(path))
            self.assertEqual(path.read_bytes(), b"abcd")
