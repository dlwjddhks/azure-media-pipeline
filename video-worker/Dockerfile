FROM python:3.12-slim-bookworm

# ffmpeg(오디오 추출) + Speech SDK 런타임 + SQL Server ODBC 드라이버
RUN apt-get update && apt-get install -y --no-install-recommends \
        ffmpeg ca-certificates curl gnupg libssl3 libasound2 unixodbc \
    && curl -fsSL https://packages.microsoft.com/keys/microsoft.asc | gpg --dearmor -o /usr/share/keyrings/microsoft-prod.gpg \
    && echo "deb [arch=amd64 signed-by=/usr/share/keyrings/microsoft-prod.gpg] https://packages.microsoft.com/debian/12/prod bookworm main" > /etc/apt/sources.list.d/mssql-release.list \
    && apt-get update && ACCEPT_EULA=Y apt-get install -y --no-install-recommends msodbcsql18 \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY video-worker/requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY common/db.py video-worker/worker.py ./

CMD ["python", "worker.py"]
