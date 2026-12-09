# /// script
# requires-python = ">=3.10"
# dependencies = ["mcp==1.26.0"]
# ///
"""Exercise the Elixir MCP server using the official Python SDK."""

import asyncio
import json
from pathlib import Path

from mcp import ClientSession, StdioServerParameters
from mcp.client.stdio import stdio_client


async def main():
    directory = Path(__file__).resolve().parents[1]
    command = StdioServerParameters(
        command="mix",
        args=["run", "--no-compile", "examples/mcp.exs"],
        cwd=str(directory),
        env={"ELIXIR_ERL_OPTIONS": "+fnu"},
    )
    async with stdio_client(command) as (reader, writer):
        async with ClientSession(reader, writer) as session:
            await session.initialize()
            tools = {tool.name for tool in (await session.list_tools()).tools}
            assert tools == {"capacity.search.submit", "capacity.search.status"}

            arguments = {"request_id": "sdk-demo", "input": {"pool_ref": "public"}}
            accepted = await session.call_tool("capacity.search.submit", arguments)
            assert accepted.isError is False
            assert accepted.structuredContent == {"request_id": "sdk-demo", "status": "submitted"}

            observed = await session.call_tool(
                "capacity.search.status",
                {"request_id": "sdk-demo"},
            )
            assert observed.isError is False
            assert observed.structuredContent == {
                "request_id": "sdk-demo",
                "status": "completed",
                "sequence": 3,
                "output": {"unit_refs": []},
            }
            print(json.dumps(observed.structuredContent))


if __name__ == "__main__":
    asyncio.run(main())
