"""Private JSON-lines bridge for bundled adapters. No request data in diagnostics."""
import asyncio
import importlib.util
import json
from pathlib import Path
import re
import sys
from functools import cache
from types import ModuleType
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))
from provider_errors import ProviderError

PUBLIC_ERRORS = frozenset({
    "browser", "unauthorized", "unavailable", "credentials", "session",
    "redirect", "login_form", "rate_limited",
})


@cache
def descriptor(name: str) -> dict[str, Any]:
    if not re.fullmatch(r"[a-z0-9][a-z0-9_-]{0,63}", name):
        raise ProviderError("unavailable")
    return json.loads(Path(__file__).with_name(name + ".provider.json").read_text("utf-8"))


@cache
def adapter(name: str, download: bool) -> ModuleType:
    if not re.fullmatch(r"[a-z0-9][a-z0-9_-]{0,63}", name) or name == "worker":
        raise ValueError()
    path = Path(__file__).with_name(name + ".py")
    if download:
        path = path.parent / "downloads" / path.name
    if path.is_symlink():
        raise ValueError()
    spec = importlib.util.spec_from_file_location("adapter_" + name, path)
    if spec is None or spec.loader is None:
        raise ImportError()
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def emit(key: int, **payload: Any) -> None:
    line = json.dumps(dict(id=key, **payload), allow_nan=False)
    if len(line) > 32 * 1024 * 1024:
        raise ValueError()
    print(line, flush=True)


async def main() -> None:
    tasks: dict[int, asyncio.Task[None]] = {}
    replies: dict[int, asyncio.Future[dict[str, Any]]] = {}

    async def run(key: int, name: str, plan: dict[str, Any], private: dict[str, Any] | None) -> None:
        lock = asyncio.Lock()

        async def request(**params: Any) -> dict[str, Any]:
            async with lock:
                future: asyncio.Future[dict[str, Any]] = asyncio.get_running_loop().create_future()
                replies[key] = future
                emit(key, request=params)
                return await future

        try:
            operation = plan["operation"]
            manifest = descriptor(name)
            required = "download" if operation == "transfer" else operation
            if required not in manifest["capabilities"]:
                raise ProviderError("unavailable")
            if manifest.get("transport") != "library" or operation == "transfer":
                raise ProviderError("unavailable")
            if operation == "download" or (operation == "verifySession" and private and private.get("originals")):
                if (not manifest.get("receiveSession") or not private
                        or "download" not in manifest["capabilities"]
                        or manifest.get("downloadProtocol") != "originals-v1"):
                    raise ProviderError("unavailable")
                module = adapter(name, True)
                result = await module.originals(operation, plan["input"], private, request,
                                                adapter(name, False), manifest["downloadMedia"])
                emit(key, result=result)
                return
            module = adapter(name, False)
            if operation in ("login", "purchases", "verifySession"):
                portal = manifest.get("localSession")
                receiver = manifest.get("receiveSession")
                if (private is None or not (portal or receiver)
                        or (operation == "login" and not portal)):
                    raise ProviderError("unavailable")
                result, session = await module.account(operation, plan["input"], private, request)
                emit(key, result=result, session=session)
                return
            result = await module.invoke(operation, plan["input"], request)
            emit(key, result=result)
        except ProviderError as error:
            emit(key, error=str(error) if str(error) in PUBLIC_ERRORS else True)
        except Exception:
            emit(key, error=True)
        finally:
            tasks.pop(key, None)
            replies.pop(key, None)

    while line := await asyncio.to_thread(sys.stdin.buffer.readline, 32 * 1024 * 1024):
        if len(line) >= 32 * 1024 * 1024 and not line.endswith(b"\n"):
            # Discard the remainder of the oversized line without crashing other tasks.
            while extra := await asyncio.to_thread(sys.stdin.buffer.readline, 65536):
                if extra.endswith(b"\n"):
                    break
            continue
        try:
            message = json.loads(line)
            if not isinstance(message, dict) or type(message.get("id")) is not int:
                continue
        except (ValueError, TypeError):
            continue
        key = message["id"]
        if "plan" in message:
            tasks[key] = asyncio.create_task(run(key, message["provider"], message["plan"], message.pop("private", None)))
        elif "cancel" in message and key in tasks:
            tasks[key].cancel()
        elif key in replies and not replies[key].done():
            replies[key].set_result(message["response"])


if __name__ == "__main__":
    asyncio.run(main())
