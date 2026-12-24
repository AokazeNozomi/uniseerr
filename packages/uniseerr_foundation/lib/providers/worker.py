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
from native_http import NativeHttp, ProviderError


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

    async def run(key: int, name: str, plan: dict[str, Any]) -> None:
        lock = asyncio.Lock()

        async def request(**params: Any) -> dict[str, Any]:
            async with lock:
                future: asyncio.Future[dict[str, Any]] = asyncio.get_running_loop().create_future()
                replies[key] = future
                emit(key, request=params)
                return await future

        try:
            operation = plan["operation"]
            network = NativeHttp(request)
            if operation == "transfer":
                if not Path(__file__).with_name("downloads").joinpath(name + ".py").is_file():
                    raise ProviderError("unavailable")
                result = await network.request(**plan["input"])
            else:
                module = adapter(name, operation == "download")
                result = await module.invoke(operation, plan["input"], network.request)
            emit(key, result=result)
        except ProviderError as error:
            emit(key, error=str(error))
        except Exception:
            emit(key, error=True)
        finally:
            tasks.pop(key, None)
            replies.pop(key, None)

    while line := await asyncio.to_thread(sys.stdin.buffer.readline, 32 * 1024 * 1024):
        message = json.loads(line)
        key = message["id"]
        if "plan" in message:
            tasks[key] = asyncio.create_task(run(key, message["provider"], message["plan"]))
        elif "cancel" in message and key in tasks:
            tasks[key].cancel()
        elif key in replies and not replies[key].done():
            replies[key].set_result(message["response"])


if __name__ == "__main__":
    asyncio.run(main())
