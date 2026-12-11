# /// script
# requires-python = ">=3.10"
# dependencies = ["mcp==1.26.0", "httpx==0.28.1"]
# ///
"""Run the official Python MCP client over HTTP against the Animalia demo."""

import asyncio
import json
from pathlib import Path

import httpx
from mcp import ClientSession
from mcp.client.streamable_http import streamable_http_client


async def read_server_url(server):
    startup_lines = []
    async for line in server.stdout:
        line = line.decode().strip()
        if line.startswith("URL http://127.0.0.1:"):
            return line.removeprefix("URL ")
        startup_lines.append(line)
    raise RuntimeError("Animalia did not start.\n" + "\n".join(startup_lines))


async def wait_for_completion(session, request_id):
    while True:
        result = await session.call_tool("gip.request.status", {"request_id": request_id})
        outcome = result.structuredContent
        assert not result.isError and outcome, result
        if outcome["status"] == "completed":
            return outcome
        assert outcome["status"] in {"awaiting_approval", "admitted"}, outcome
        await asyncio.sleep(0.1)


async def run_client(server, base_url):
    headers = {"Authorization": "Bearer alice-demo"}
    async with (
        httpx.AsyncClient(headers=headers, timeout=10, trust_env=False) as http,
        streamable_http_client(base_url + "/services/mcp", http_client=http) as (
            reader,
            writer,
            _session_id,
        ),
        ClientSession(reader, writer) as session,
    ):
        hello = await session.initialize()
        assert hello.protocolVersion == "2025-11-25"

        tool_names = [tool.name for tool in (await session.list_tools()).tools]
        assert tool_names == ["animals.report.v1.0", "gip.request.status"]
        print("MCP tools/list", ", ".join(tool_names))

        arguments = {
            "request_id": "sdk-http-1",
            "input": {"description": "Injured dog", "location": "Como"},
        }
        pending = await session.call_tool("animals.report.v1.0", arguments)
        assert not pending.isError and pending.structuredContent == {
            "request_id": "sdk-http-1",
            "status": "awaiting_approval",
            "sequence": 2,
        }, pending
        print("MCP submit", json.dumps(pending.structuredContent))

        # Send the operator decision through the local terminal of the demo.
        server.stdin.write(b"sdk-http-1\n")
        await server.stdin.drain()

        outcome = await asyncio.wait_for(wait_for_completion(session, "sdk-http-1"), 10)
        assert outcome == {
            "request_id": "sdk-http-1",
            "status": "completed",
            "sequence": 4,
            "output": {"report_count": 1},
        }, outcome

        replay = await session.call_tool("animals.report.v1.0", arguments)
        assert not replay.isError and replay.structuredContent == outcome, replay
        print("MCP status", json.dumps(outcome))


async def stop_server(server, check_exit):
    if server.returncode is None:
        try:
            remaining_output, _ = await asyncio.wait_for(server.communicate(b"quit\n"), 10)
        except asyncio.TimeoutError:
            server.kill()
            await server.communicate()
            if check_exit:
                raise RuntimeError("Animalia did not stop after the operator quit command.")
            return
    else:
        remaining_output, _ = await server.communicate()

    if check_exit and server.returncode != 0:
        raise RuntimeError(f"Animalia exited with {server.returncode}.\n{remaining_output.decode()}")


async def main():
    repository = Path(__file__).resolve().parents[1]
    server = await asyncio.create_subprocess_exec(
        "mix",
        "run",
        "examples/governed_service.exs",
        "--serve",
        cwd=repository,
        stdin=asyncio.subprocess.PIPE,
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.STDOUT,
    )
    succeeded = False
    try:
        base_url = await asyncio.wait_for(read_server_url(server), 60)
        await asyncio.wait_for(run_client(server, base_url), 30)
        succeeded = True
    finally:
        await stop_server(server, check_exit=succeeded)


if __name__ == "__main__":
    asyncio.run(main())
