"""Private JSON-lines bridge for bundled adapters. No request data in diagnostics."""
import asyncio
import importlib.util
import json
from pathlib import Path
import re
import sys
from functools import cache


@cache
def adapter(name):
    if not re.fullmatch(r"[a-z0-9][a-z0-9_-]{0,63}", name) or name == "worker":
        raise ValueError()
    path = Path(__file__).with_name(name + ".py")
    if path.is_symlink():
        raise ValueError()
    spec = importlib.util.spec_from_file_location("adapter_" + name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def emit(key, **payload):
    print(json.dumps(dict(id=key, **payload), allow_nan=False), flush=True)


async def main():
    tasks = {}
    replies = {}

    async def run(key, name, plan):
        async def request(**params):
            future = asyncio.get_running_loop().create_future()
            replies[key] = future
            emit(key, request=params)
            return await future

        try:
            result = await adapter(name).invoke(plan, request)
            emit(key, result=result)
        except Exception:
            emit(key, error=True)
        finally:
            tasks.pop(key, None)
            replies.pop(key, None)

    while line := await asyncio.to_thread(sys.stdin.buffer.readline):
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
