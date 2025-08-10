import asyncio
from typing import Any, Dict, List

from mcp import ClientSession  # pip install mcp>=1.0.0b6
from mcp.client.stdio import stdio_client, StdioServerParameters
from mcp.client.sse import sse_client
from mcp.client.streamable_http import streamablehttp_client


class MCPServerHandle:
    def __init__(self, server_cfg: Dict[str, Any], cache_tools: bool = True):
        self.cfg = server_cfg
        self.cache_tools = cache_tools
        self._tools_cache = None
        self._lock = asyncio.Lock()

    async def _connect(self):
        t = self.cfg.get("transport")
        if t == "stdio":
            params = StdioServerParameters(
                command=self.cfg["command"],
                args=self.cfg.get("args", []),
                env=self.cfg.get("env", {}),
            )
            return stdio_client(params)
        if t == "sse":
            return sse_client(self.cfg["url"], headers=self.cfg.get("headers"))
        if t == "streamable":
            return streamablehttp_client(self.cfg["url"])
        raise ValueError(f"Unsupported MCP transport: {t}")

    def _filter_tools(self, tool_list):
        allowed = set(self.cfg.get("allowed_tools") or [])
        blocked = set(self.cfg.get("blocked_tools") or [])
        tools = []
        for t in tool_list.tools:
            name = getattr(t, "name", None) or t.model_dump().get("name")
            if allowed and name not in allowed:
                continue
            if name in blocked:
                continue
            tools.append(t)
        class _Wrap:
            def __init__(self, tools): self.tools = tools
        return _Wrap(tools)

    async def list_tools(self):
        if self.cache_tools and self._tools_cache is not None:
            return self._tools_cache
        async with self._lock:
            if self.cache_tools and self._tools_cache is not None:
                return self._tools_cache
            async with (await self._connect()) as (read, write, *rest):
                async with ClientSession(read, write) as session:
                    await session.initialize()
                    tools = await session.list_tools()
                    tools = self._filter_tools(tools)
                    self._tools_cache = tools
                    return tools

    async def call_tool(self, name: str, arguments: Dict[str, Any]):
        allowed = set(self.cfg.get("allowed_tools") or [])
        blocked = set(self.cfg.get("blocked_tools") or [])
        if allowed and name not in allowed:
            raise PermissionError(f"Tool '{name}' not allowed by server policy")
        if name in blocked:
            raise PermissionError(f"Tool '{name}' is blocked by server policy")
        async with (await self._connect()) as (read, write, *rest):
            async with ClientSession(read, write) as session:
                await session.initialize()
                return await session.call_tool(name, arguments=arguments)


class MCPManager:
    def __init__(self, servers_cfg: List[Dict[str, Any]], cache_tools: bool = True):
        self.servers: Dict[str, MCPServerHandle] = {
            s["id"]: MCPServerHandle(s, cache_tools=cache_tools) for s in servers_cfg
        }

    def server(self, sid: str) -> MCPServerHandle:
        if sid not in self.servers:
            raise KeyError(f"MCP server '{sid}' not found")
        return self.servers[sid]
