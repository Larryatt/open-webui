#!/usr/bin/env bash
set -euo pipefail

root="${1:-.}"
cd "$root"

echo "==> Creating files…"

mkdir -p backend/open_webui/{mcp,routers,utils}

# --- env_zup.py (env-only config; v0.6.5 has no PersistentConfig) ---
cat > backend/open_webui/env_zup.py <<'PY'
import os

def _env_bool(name: str, default: bool=False) -> bool:
    v = os.getenv(name)
    if v is None: return default
    return v.strip().lower() in ("1","true","yes","on")

def _env_int(name: str, default: int) -> int:
    v = os.getenv(name)
    try:
        return int(v) if v is not None else default
    except Exception:
        return default

# Branding (used by our minimal panel)
WEBUI_NAME = os.getenv("WEBUI_NAME", "Z-UP Assistant")

# MCP
MCP_ENABLE = _env_bool("MCP_ENABLE", True)
MCP_CACHE_TOOLS = _env_bool("MCP_CACHE_TOOLS", True)
MCP_SERVERS = os.getenv("MCP_SERVERS", """
[
  {
    "id": "fs",
    "transport": "stdio",
    "command": "npx",
    "args": ["-y","@modelcontextprotocol/server-filesystem","/workspace"],
    "allowed_tools": ["read_file","write_file","list_directory"],
    "env": {}
  }
]
""").strip()

# Dify workflow gateway (bypass RAG/chunking)
WORKFLOW_GATEWAY_ENABLE = _env_bool("WORKFLOW_GATEWAY_ENABLE", False)
WORKFLOW_GATEWAY_PROVIDER = os.getenv("WORKFLOW_GATEWAY_PROVIDER", "dify")
WORKFLOW_GATEWAY_BYPASS_ALL = _env_bool("WORKFLOW_GATEWAY_BYPASS_ALL", True)
WORKFLOW_GATEWAY_ALLOW_QUERY_FLAG = _env_bool("WORKFLOW_GATEWAY_ALLOW_QUERY_FLAG", True)
DIFY_BASE_URL = os.getenv("DIFY_BASE_URL", "https://api.dify.ai/v1")
DIFY_API_KEY = os.getenv("DIFY_API_KEY", "")
DIFY_RESPONSE_MODE = os.getenv("DIFY_RESPONSE_MODE", "blocking")  # blocking|streaming
DIFY_USER_FALLBACK = os.getenv("DIFY_USER_FALLBACK", "webui-user")
DIFY_INPUT_FIELD = os.getenv("DIFY_INPUT_FIELD", "text")
DIFY_PASS_TEXT = _env_bool("DIFY_PASS_TEXT", True)
DIFY_TIMEOUT_SEC = _env_int("DIFY_TIMEOUT_SEC", 95)
PY

# --- mcp/manager.py ---
cat > backend/open_webui/mcp/manager.py <<'PY'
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
PY

# --- routers/mcp.py ---
cat > backend/open_webui/routers/mcp.py <<'PY'
from __future__ import annotations
import json
from typing import Any, Dict

from fastapi import APIRouter, Depends, HTTPException, Request
from fastapi.responses import HTMLResponse, JSONResponse
from pydantic import BaseModel

from open_webui import env_zup as ENV
from open_webui.mcp.manager import MCPManager

try:
    from open_webui.routers.auths import get_current_user
except Exception:
    try:
        from open_webui.routers.auth import get_current_user
    except Exception:
        async def get_current_user():
            return None

router = APIRouter(prefix="/api/v1/mcp", tags=["mcp"])

def _get_manager(_: Request) -> MCPManager:
    if not ENV.MCP_ENABLE:
        raise HTTPException(status_code=400, detail="MCP disabled")
    try:
        servers = json.loads(ENV.MCP_SERVERS)
        if not isinstance(servers, list):
            raise ValueError("MCP_SERVERS must be a JSON array")
    except Exception as e:
        raise HTTPException(status_code=500, detail=f"Invalid MCP_SERVERS: {e}")
    return MCPManager(servers, cache_tools=ENV.MCP_CACHE_TOOLS)

@router.get("", response_class=HTMLResponse)
async def mcp_min_panel(_: Any = Depends(get_current_user)):
    brand = getattr(ENV, "WEBUI_NAME", "Z-UP Assistant")
    return HTMLResponse(f"""
<!doctype html><meta charset="utf-8"/>
<title>{brand} — MCP Tools</title>
<style>body{{font-family:system-ui;max-width:980px;margin:24px auto;padding:0 16px}}
textarea,input,select,button{{font:inherit}} textarea{{width:100%;min-height:120px}}
pre{{background:#f6f6f6;padding:12px;border-radius:8px;overflow:auto}}</style>
<h1>{brand} — MCP Tools</h1>
<p>Use your normal WebUI auth; or paste a Bearer token below.</p>
<label>Bearer token: <input id="tok" style="width:420px"/></label>
<button id="load">Load servers</button>
<pre id="status">Click "Load servers"…</pre>
<div id="tools" style="display:none">
  <h2>Call MCP Tool</h2>
  <label>Server: <select id="server"></select></label>
  <label>Tool: <select id="tool"></select></label>
  <p>Arguments (JSON):</p>
  <textarea id="args">{{}}</textarea>
  <p><button id="run">Run</button></p>
  <h3>Result</h3>
  <pre id="out"></pre>
</div>
<script>
const $=s=>document.querySelector(s);
const H=()=>{const t=$("#tok").value.trim();return t?{Authorization:"Bearer "+t}:{}};
$("#load").onclick=async()=>{
  $("#status").textContent="Loading…"; $("#out").textContent="";
  const r=await fetch("./servers",{headers:H()});
  if(!r.ok){$("#status").textContent="Error "+r.status+": "+await r.text();return;}
  const d=await r.json(); $("#status").textContent="Loaded "+d.servers.length+" server(s)";
  $("#tools").style.display="block";
  const selS=$("#server"), selT=$("#tool");
  selS.innerHTML=""; d.servers.forEach(s=>{const o=document.createElement("option");o.value=s.id;o.textContent=s.id;selS.appendChild(o);});
  function fill(){ selT.innerHTML=""; const s=d.servers.find(x=>x.id===selS.value)||{tools:[]};
    s.tools.forEach(t=>{const n=t.name || (t?.metadata?.name)||""; const o=document.createElement("option");o.value=n;o.textContent=n; selT.appendChild(o);});}
  selS.onchange=fill; fill();
};
$("#run").onclick=async()=>{
  $("#out").textContent="Running…";
  let args={}; try{ args=JSON.parse($("#args").value||"{}");}catch(e){ $("#out").textContent="Bad JSON: "+e; return;}
  const body=JSON.stringify({server_id:$("#server").value, tool:$("#tool").value, arguments:args});
  const r=await fetch("./call",{method:"POST",headers:{"Content-Type":"application/json",...H()},body});
  const txt=await r.text(); $("#out").textContent=(r.ok?"":"Error "+r.status+":\n")+txt;
};
</script>
""")

@router.get("/servers")
async def list_servers(request: Request, user=Depends(get_current_user)):
    m = _get_manager(request)
    out = []
    for sid, h in m.servers.items():
        tools = await h.list_tools()
        out.append({"id": sid, "tools": [t.model_dump() if hasattr(t,"model_dump") else t.__dict__ for t in tools.tools]})
    return {"servers": out}

class CallBody(BaseModel):
    server_id: str
    tool: str
    arguments: Dict[str, Any] = {}

@router.post("/call")
async def call_tool(body: CallBody, request: Request, user=Depends(get_current_user)):
    m = _get_manager(request)
    if body.server_id not in m.servers:
        raise HTTPException(status_code=404, detail="server not found")
    try:
        result = await m.server(body.server_id).call_tool(body.tool, body.arguments)
    except PermissionError as e:
        raise HTTPException(status_code=403, detail=str(e))
    except Exception as e:
        raise HTTPException(status_code=502, detail=f"call failed: {e}")
    try:
        return JSONResponse(result.model_dump())
    except Exception:
        return JSONResponse({"content": getattr(result, "content", None), "raw": str(result)})
PY

# --- routers/workflow.py ---
cat > backend/open_webui/routers/workflow.py <<'PY'
from typing import Optional
import httpx
from fastapi import APIRouter, UploadFile, File, Form, HTTPException, Request
from open_webui import env_zup as ENV
from open_webui.utils.docs import extract_text_from_upload

router = APIRouter(prefix="/api/v1/workflow", tags=["workflow"])

@router.post("/upload")
async def upload_to_workflow(
    request: Request,
    file: UploadFile = File(...),
    user: Optional[str] = Form(None),
    response_mode: Optional[str] = Form(None),
    input_text: Optional[str] = Form(None),
    bypass: Optional[bool] = Form(None),
):
    if not ENV.WORKFLOW_GATEWAY_ENABLE:
        raise HTTPException(status_code=400, detail="Workflow gateway disabled")

    bypass_effective = ENV.WORKFLOW_GATEWAY_BYPASS_ALL
    if ENV.WORKFLOW_GATEWAY_ALLOW_QUERY_FLAG and bypass is not None:
        bypass_effective = bool(bypass)
    if not bypass_effective:
        raise HTTPException(status_code=400, detail="Bypass disabled for this request")

    base = ENV.DIFY_BASE_URL.rstrip("/")
    timeout = httpx.Timeout(ENV.DIFY_TIMEOUT_SEC)
    headers = {"Authorization": f"Bearer {ENV.DIFY_API_KEY}"}

    async with httpx.AsyncClient(timeout=timeout) as client:
        # 1) upload the file to Dify
        raw = await file.read()
        files = {"file": (file.filename, raw, file.content_type or "application/octet-stream")}
        r = await client.post(f"{base}/files/upload", headers=headers, files=files)
        if r.status_code not in (200, 201):
            raise HTTPException(status_code=502, detail=f"Dify upload failed: {r.status_code} {r.text}")
        meta = r.json()  # includes id

        # 2) optional full-text
        text_payload = input_text
        if text_payload is None and ENV.DIFY_PASS_TEXT:
            text_payload = await extract_text_from_upload(file.filename, raw)

        inputs = {}
        if text_payload is not None:
            inputs[ENV.DIFY_INPUT_FIELD] = text_payload

        # 3) run workflow
        resp_mode = (response_mode or ENV.DIFY_RESPONSE_MODE).lower()
        payload = {
            "inputs": inputs,
            "response_mode": resp_mode,  # "blocking" or "streaming"
            "user": user or ENV.DIFY_USER_FALLBACK,
            "files": [
                {"type": "file", "transfer_method": "local_file", "upload_file_id": meta["id"]}
            ],
        }
        r2 = await client.post(f"{base}/workflows/run", headers=headers, json=payload)
        if r2.status_code not in (200, 202):
            raise HTTPException(status_code=502, detail=f"Dify run failed: {r2.status_code} {r2.text}")
        return r2.json()
PY

# --- utils/docs.py (simple extractors) ---
cat > backend/open_webui/utils/docs.py <<'PY'
import io
from pathlib import Path

def _pdf_text(b: bytes) -> str:
    try:
        import fitz  # PyMuPDF
        doc = fitz.open(stream=b, filetype="pdf")
        return "\n".join(page.get_text() for page in doc)
    except Exception:
        return ""

def _docx_text(b: bytes) -> str:
    try:
        import docx
        d = docx.Document(io.BytesIO(b))
        return "\n".join(p.text for p in d.paragraphs)
    except Exception:
        return ""

async def extract_text_from_upload(filename: str, b: bytes) -> str:
    ext = Path(filename).suffix.lower()
    if ext == ".pdf":
        return _pdf_text(b)
    if ext == ".docx":
        return _docx_text(b)
    try:
        return b.decode("utf-8", errors="ignore")
    except Exception:
        return ""
PY

# --- main_zup.py (wrapper that registers our routers without touching original main.py) ---
cat > backend/open_webui/main_zup.py <<'PY'
"""
Run with: uvicorn open_webui.main_zup:app --host 0.0.0.0 --port 8080
"""
from open_webui.main import app  # re-use original FastAPI app

try:
    from open_webui.routers import mcp as mcp_router
    from open_webui.routers import workflow as workflow_router
    app.include_router(mcp_router.router)
    app.include_router(workflow_router.router)
except Exception as e:
    import logging
    logging.getLogger(__name__).warning("Z-UP routers not registered: %s", e)

__all__ = ["app"]
PY

echo "==> Staging & committing…"
git add backend/open_webui/{env_zup.py,main_zup.py} \
        backend/open_webui/mcp/manager.py \
        backend/open_webui/routers/{mcp.py,workflow.py} \
        backend/open_webui/utils/docs.py

git commit -m "Z-UP: MCP client, Dify workflow upload (bypass RAG), env config, main_zup launcher" || {
  echo "Nothing to commit (maybe already applied)."
}

echo "==> Done."
echo
echo "Next steps:"
echo "  1) pip install mcp httpx PyMuPDF python-docx"
echo "  2) export WEBUI_NAME='Z-UP Assistant' && export MCP_ENABLE=true"
echo "  3) uvicorn open_webui.main_zup:app --host 0.0.0.0 --port 8080"
