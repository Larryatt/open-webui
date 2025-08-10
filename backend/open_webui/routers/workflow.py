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
