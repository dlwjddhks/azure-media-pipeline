"""SQL 초기화: jobs 테이블 생성.
Cloud Shell에서 Entra ID 관리자(현재 로그인 사용자)의 az CLI 토큰으로 접속한다.
사용법: python3 sql_init.py <server>.database.windows.net <db>
"""
import os
import struct
import sys
import time

import pyodbc
from azure.identity import AzureCliCredential

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "common"))
from db import SCHEMA_SQL  # noqa: E402

server, database = sys.argv[1:3]
driver = next(d for d in ("ODBC Driver 18 for SQL Server", "ODBC Driver 17 for SQL Server") if d in pyodbc.drivers())
token = AzureCliCredential().get_token("https://database.windows.net/.default").token.encode("utf-16-le")
packed = struct.pack(f"<I{len(token)}s", len(token), token)

for attempt in range(6):
    try:
        conn = pyodbc.connect(
            f"Driver={{{driver}}};Server=tcp:{server},1433;Database={database};Encrypt=yes;Connection Timeout=60",
            attrs_before={1256: packed}, autocommit=True)
        break
    except pyodbc.Error as e:
        print("연결 재시도:", e)
        time.sleep(20)
else:
    sys.exit("SQL 연결 실패")

cur = conn.cursor()
cur.execute(SCHEMA_SQL)
print("SQL 초기화 완료:", [r[0] for r in cur.execute("SELECT name FROM sys.tables").fetchall()])
