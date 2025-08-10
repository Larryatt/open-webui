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
