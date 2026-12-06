"""이미지 OCR 함수 (Azure Functions, 큐 트리거, 서버리스 자동 확장).

image-jobs 큐에 Event Grid(BlobCreated) 메시지가 들어오면 실행된다.
처리 흐름: Blob 다운로드 → Azure AI Vision(Image Analysis 4.0 Read) → SQL 갱신
실패 시 Functions 런타임이 자동 재시도하고, maxDequeueCount 초과 시 image-jobs-poison 큐로 격리한다.
"""
import base64
import json
import logging
import os
import time

import azure.functions as func
import requests
from azure.storage.blob import BlobServiceClient

import db

app = func.FunctionApp()
blob_svc = BlobServiceClient.from_connection_string(os.environ["JobsStorage"])
VISION_ENDPOINT = os.environ["VISION_ENDPOINT"].rstrip("/")
VISION_KEY = os.environ["VISION_KEY"]
WORKER = os.getenv("WEBSITE_INSTANCE_ID", os.getenv("HOSTNAME", "func"))[:12] or "func"


def ocr(image: bytes) -> str:
    url = f"{VISION_ENDPOINT}/computervision/imageanalysis:analyze?api-version=2024-02-01&features=read"
    for attempt in range(5):
        r = requests.post(url, data=image, timeout=60, headers={
            "Ocp-Apim-Subscription-Key": VISION_KEY, "Content-Type": "application/octet-stream"})
        if r.status_code == 429:  # F0: 분당 20건 제한 → 대기 후 재시도
            wait = int(r.headers.get("Retry-After", "5")) + attempt * 3
            logging.warning("Vision 429, %ds 대기", wait)
            time.sleep(wait)
            continue
        r.raise_for_status()
        blocks = r.json().get("readResult", {}).get("blocks", [])
        return "\n".join(line["text"] for b in blocks for line in b.get("lines", []))
    raise RuntimeError("Vision API 호출 한도 초과 (재시도 후에도 429)")


@app.queue_trigger(arg_name="msg", queue_name="image-jobs", connection="JobsStorage")
def image_ocr(msg: func.QueueMessage) -> None:
    body = msg.get_body().decode("utf-8")
    try:
        event = json.loads(body)
    except json.JSONDecodeError:  # Event Grid → Storage Queue 메시지는 base64로 인코딩되어 들어온다
        event = json.loads(base64.b64decode(body))
    if isinstance(event, list):
        event = event[0]
    blob_name = event["subject"].split("/blobs/", 1)[1]
    worker = f"func-{WORKER}"
    logging.info("OCR 시작 %s (dequeue=%s)", blob_name, msg.dequeue_count)

    db.mark_processing(blob_name, "image", worker)
    try:
        data = blob_svc.get_blob_client("uploads", blob_name).download_blob().readall()
        text = ocr(data) or "(추출된 텍스트 없음)"
        db.mark_done(blob_name, text)
        logging.info("OCR 완료 %s: %d자", blob_name, len(text))
    except Exception as e:
        db.mark_failed(blob_name, str(e))
        raise  # 런타임이 재시도 / poison 처리
