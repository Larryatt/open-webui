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
