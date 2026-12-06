"""Azure SQL 접속 헬퍼 (Managed Identity 토큰 인증, 비밀번호 없음).

web / video-worker / functions 에 동일한 파일을 복사해서 사용한다.
서버리스 DB가 자동 일시 중지 상태이면 첫 연결이 실패할 수 있으므로 재시도한다.
"""
import os
import struct
import time
import logging

import pyodbc
from azure.identity import DefaultAzureCredential

_cred = DefaultAzureCredential()
_SQL_COPT_SS_ACCESS_TOKEN = 1256

SCHEMA_SQL = """
IF OBJECT_ID('dbo.jobs') IS NULL
CREATE TABLE dbo.jobs (
    id           UNIQUEIDENTIFIER NOT NULL PRIMARY KEY DEFAULT NEWID(),
    file_name    NVARCHAR(260)  NULL,
    blob_name    NVARCHAR(300)  NOT NULL UNIQUE,
    media_type   VARCHAR(10)    NOT NULL,          -- image | video
    status       VARCHAR(20)    NOT NULL,          -- PENDING | PROCESSING | DONE | FAILED
    result_text  NVARCHAR(MAX)  NULL,              -- OCR 텍스트 / 자막 전체 텍스트
    result_blob  NVARCHAR(300)  NULL,              -- results 컨테이너의 SRT 파일명
    error        NVARCHAR(1000) NULL,
    worker       VARCHAR(100)   NULL,              -- 처리한 인스턴스(레플리카) 이름
    created_at   DATETIME2      NOT NULL DEFAULT SYSUTCDATETIME(),
    started_at   DATETIME2      NULL,
    finished_at  DATETIME2      NULL,
    duration_ms  INT            NULL
);
"""


def _driver() -> str:
    installed = pyodbc.drivers()
    for name in ("ODBC Driver 18 for SQL Server", "ODBC Driver 17 for SQL Server"):
        if name in installed:
            return name
    raise RuntimeError(f"SQL Server ODBC 드라이버가 없습니다: {installed}")


def connect(retries: int = 4) -> pyodbc.Connection:
    conn_str = (
        f"Driver={{{_driver()}}};Server=tcp:{os.environ['SQL_SERVER']},1433;"
        f"Database={os.environ['SQL_DB']};Encrypt=yes;TrustServerCertificate=no;"
        "Connection Timeout=60"
    )
    last = None
    for attempt in range(1, retries + 1):
        try:
            token = _cred.get_token("https://database.windows.net/.default").token.encode("utf-16-le")
            packed = struct.pack(f"<I{len(token)}s", len(token), token)
            return pyodbc.connect(conn_str, attrs_before={_SQL_COPT_SS_ACCESS_TOKEN: packed})
        except pyodbc.Error as e:  # 40613: DB 재개(resume) 중
            last = e
            logging.warning("SQL 연결 실패 (%d/%d): %s", attempt, retries, e)
            time.sleep(15 * attempt)
    raise last


def ensure_schema() -> None:
    with connect() as c:
        c.execute(SCHEMA_SQL)
        c.commit()


def mark_processing(blob_name: str, media_type: str, worker: str) -> None:
    """작업 시작 기록. 웹을 거치지 않고 업로드된 파일이면 행을 새로 만든다."""
    with connect() as c:
        c.execute(
            """
            MERGE dbo.jobs AS t
            USING (SELECT ? AS blob_name) AS s ON t.blob_name = s.blob_name
            WHEN MATCHED THEN UPDATE SET status='PROCESSING', worker=?, started_at=SYSUTCDATETIME(), error=NULL
            WHEN NOT MATCHED THEN INSERT (file_name, blob_name, media_type, status, worker, started_at)
                 VALUES (?, ?, ?, 'PROCESSING', ?, SYSUTCDATETIME());
            """,
            blob_name, worker, blob_name, blob_name, media_type, worker,
        )
        c.commit()


def mark_done(blob_name: str, result_text: str, result_blob: str | None = None) -> None:
    with connect() as c:
        c.execute(
            """
            UPDATE dbo.jobs SET status='DONE', result_text=?, result_blob=?, finished_at=SYSUTCDATETIME(),
                   duration_ms=DATEDIFF(millisecond, created_at, SYSUTCDATETIME())
            WHERE blob_name=?
            """,
            result_text, result_blob, blob_name,
        )
        c.commit()


def mark_failed(blob_name: str, error: str) -> None:
    with connect() as c:
        c.execute(
            "UPDATE dbo.jobs SET status='FAILED', error=?, finished_at=SYSUTCDATETIME() WHERE blob_name=?",
            error[:1000], blob_name,
        )
        c.commit()
