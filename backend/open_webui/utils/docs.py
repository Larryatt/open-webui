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
