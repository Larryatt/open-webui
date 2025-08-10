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
