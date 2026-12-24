import asyncio
from pathlib import Path
from typing import Any
from native_http import Message, ProviderError


async def save(response: Any, destination: Path, limit: int) -> Message:
    total = 0
    handle = destination.open("xb")
    try:
        with handle:
            async for chunk in response.aiter_content():
                total += len(chunk)
                if total > limit:
                    raise ProviderError("limit")
                await asyncio.to_thread(handle.write, chunk)
            if not total:
                raise ProviderError("empty")
        return {"bytes": total}
    except BaseException:
        destination.unlink(missing_ok=True)
        raise
