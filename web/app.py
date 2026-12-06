"""웹 포털 (Azure Container Apps, HTTP 요청 수에 따라 0~N 레플리카 자동 확장).

- 파일 자체는 서버를 거치지 않는다: 서버는 짧은 수명의 SAS URL만 발급하고 브라우저가 Blob에 직접 업로드한다 (Valet Key 패턴).
- 업로드 이후 처리는 Event Grid → Storage Queue → (Functions / Container Apps Job) 이 비동기로 수행한다.
- 모든 Azure 인증은 Managed Identity. 코드와 설정에 키/비밀번호가 없다.
"""
import os
import re
import socket
import uuid
from datetime import datetime, timedelta, timezone
from threading import Lock

from azure.identity import DefaultAzureCredential
from azure.storage.blob import BlobSasPermissions, BlobServiceClient, generate_blob_sas
from fastapi import FastAPI, HTTPException
from fastapi.responses import FileResponse, PlainTextResponse
from pydantic import BaseModel

import db

ACCOUNT = os.environ["STORAGE_ACCOUNT"]
blob_svc = BlobServiceClient(f"https://{ACCOUNT}.blob.core.windows.net", credential=DefaultAzureCredential())

IMAGE_EXT = {".jpg", ".jpeg", ".png", ".bmp", ".gif", ".tiff", ".tif"}
VIDEO_EXT = {".mp4", ".mov", ".webm", ".mkv", ".m4a", ".mp3", ".wav"}
MAX_BYTES = {"image": 20 * 1024 * 1024, "video": 200 * 1024 * 1024}

app = FastAPI(title="Azure Media Pipeline")
_key_lock = Lock()
_key_cache: dict = {}


def delegation_key():
    """User Delegation Key: 계정 키 없이 Managed Identity로 SAS를 서명한다. (1시간 캐시)"""
    now = datetime.now(timezone.utc)
    with _key_lock:
        if not _key_cache or _key_cache["expires"] - now < timedelta(minutes=10):
            expires = now + timedelta(hours=1)
            _key_cache["key"] = blob_svc.get_user_delegation_key(now - timedelta(minutes=5), expires)
            _key_cache["expires"] = expires
        return _key_cache["key"]


def sas_url(container: str, blob: str, perm: BlobSasPermissions, minutes: int) -> str:
    token = generate_blob_sas(
        account_name=ACCOUNT, container_name=container, blob_name=blob,
        user_delegation_key=delegation_key(), permission=perm,
        expiry=datetime.now(timezone.utc) + timedelta(minutes=minutes),
    )
    return f"https://{ACCOUNT}.blob.core.windows.net/{container}/{blob}?{token}"


@app.on_event("startup")
def startup():
    db.ensure_schema()


class UploadRequest(BaseModel):
    file_name: str
    size: int


@app.post("/api/uploads")
def create_upload(req: UploadRequest):
    ext = os.path.splitext(req.file_name)[1].lower()
    media_type = "image" if ext in IMAGE_EXT else "video" if ext in VIDEO_EXT else None
    if not media_type:
        raise HTTPException(400, f"지원하지 않는 형식입니다: {ext}")
    if req.size > MAX_BYTES[media_type]:
        raise HTTPException(400, "파일이 너무 큽니다.")

    job_id = uuid.uuid4()
    blob_name = f"{job_id}{ext}"
    with db.connect() as c:
        c.execute(
            "INSERT INTO dbo.jobs (id, file_name, blob_name, media_type, status) VALUES (?, ?, ?, ?, 'PENDING')",
            str(job_id), req.file_name[:260], blob_name, media_type,
        )
        c.commit()
    # 쓰기 전용, 15분짜리 SAS → 브라우저가 이 URL로 PUT
    url = sas_url("uploads", blob_name, BlobSasPermissions(create=True, write=True), 15)
    return {"job_id": str(job_id), "media_type": media_type, "upload_url": url}


def _row(r) -> dict:
    return {
        "id": str(r.id), "file_name": r.file_name, "blob_name": r.blob_name, "media_type": r.media_type,
        "status": r.status, "worker": r.worker, "error": r.error,
        "created_at": r.created_at.isoformat() + "Z" if r.created_at else None,
        "finished_at": r.finished_at.isoformat() + "Z" if r.finished_at else None,
        "duration_ms": r.duration_ms,
    }


@app.get("/api/jobs")
def list_jobs(limit: int = 50):
    with db.connect() as c:
        rows = c.execute(
            "SELECT TOP (?) id, file_name, blob_name, media_type, status, worker, error, created_at, finished_at, duration_ms "
            "FROM dbo.jobs ORDER BY created_at DESC", min(limit, 200),
        ).fetchall()
        stats = c.execute(
            "SELECT status, COUNT(*) n FROM dbo.jobs GROUP BY status"
        ).fetchall()
    return {"jobs": [_row(r) for r in rows], "stats": {s.status: s.n for s in stats}, "served_by": socket.gethostname()}


def _get(job_id: str):
    with db.connect() as c:
        r = c.execute(
            "SELECT id, file_name, blob_name, media_type, status, worker, error, created_at, finished_at, duration_ms, "
            "result_text, result_blob FROM dbo.jobs WHERE id = ?", job_id,
        ).fetchone()
    if not r:
        raise HTTPException(404, "작업이 없습니다.")
    return r


@app.get("/api/jobs/{job_id}")
def get_job(job_id: uuid.UUID):
    r = _get(str(job_id))
    d = _row(r)
    d["result_text"] = r.result_text
    d["media_url"] = sas_url("uploads", r.blob_name, BlobSasPermissions(read=True), 60)
    d["has_subtitle"] = bool(r.result_blob)
    return d


def _srt(job_id: uuid.UUID) -> str:
    r = _get(str(job_id))
    if not r.result_blob:
        raise HTTPException(404, "자막이 아직 없습니다.")
    return blob_svc.get_blob_client("results", r.result_blob).download_blob().readall().decode("utf-8")


@app.get("/api/jobs/{job_id}/subtitle.srt", response_class=PlainTextResponse)
def get_srt(job_id: uuid.UUID):
    return PlainTextResponse(
        _srt(job_id), media_type="application/x-subrip; charset=utf-8",
        headers={"Content-Disposition": f'attachment; filename="{job_id}.srt"'},
    )


@app.get("/api/jobs/{job_id}/subtitle.vtt", response_class=PlainTextResponse)
def get_vtt(job_id: uuid.UUID):
    """HTML5 <video><track>은 WebVTT만 지원하므로 SRT를 변환해서 제공한다."""
    body = re.sub(r"(\d{2}:\d{2}:\d{2}),(\d{3})", r"\1.\2", _srt(job_id))
    return PlainTextResponse("WEBVTT\n\n" + body, media_type="text/vtt; charset=utf-8")


@app.get("/healthz")
def healthz():
    return {"ok": True, "host": socket.gethostname()}


@app.get("/")
def index():
    return FileResponse(os.path.join(os.path.dirname(__file__), "static", "index.html"))
