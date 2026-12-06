"""영상 자막 생성 작업자 (Azure Container Apps Job, KEDA 큐 스케일러로 0~N개 실행).

한 번 실행될 때 video-jobs 큐에서 메시지 1개를 꺼내 처리하고 종료한다.
큐 길이가 늘면 KEDA가 실행(execution) 수를 늘리고, 큐가 비면 0개로 돌아간다.

처리 흐름: 큐 메시지(Event Grid BlobCreated) → Blob 다운로드 → ffmpeg로 오디오(16kHz mono wav) 추출
          → Azure Speech 연속 인식(타임코드) → SRT 생성 → results 컨테이너 업로드 → SQL 갱신
"""
import base64
import json
import logging
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time

import azure.cognitiveservices.speech as speechsdk
from azure.identity import DefaultAzureCredential
from azure.storage.blob import BlobServiceClient, ContentSettings
from azure.storage.queue import QueueClient

import db

logging.basicConfig(level=logging.INFO, format="%(asctime)s [%(levelname)s] %(message)s")
log = logging.getLogger("video-worker")

ACCOUNT_URL_BLOB = f"https://{os.environ['STORAGE_ACCOUNT']}.blob.core.windows.net"
ACCOUNT_URL_QUEUE = f"https://{os.environ['STORAGE_ACCOUNT']}.queue.core.windows.net"
QUEUE_NAME = os.getenv("VIDEO_QUEUE", "video-jobs")
POISON_QUEUE = f"{QUEUE_NAME}-poison"
RESULTS_CONTAINER = os.getenv("RESULTS_CONTAINER", "results")
SPEECH_REGION = os.environ["SPEECH_REGION"]
SPEECH_RESOURCE_ID = os.environ["SPEECH_RESOURCE_ID"]
SPEECH_LANG = os.getenv("SPEECH_LANG", "ko-KR")
MAX_DEQUEUE = int(os.getenv("MAX_DEQUEUE", "3"))
WORKER_NAME = os.getenv("CONTAINER_APP_REPLICA_NAME") or socket.gethostname()

cred = DefaultAzureCredential()


def parse_event(content: str) -> str:
    """Event Grid 이벤트에서 blob 이름을 꺼낸다. (base64 인코딩/배열 형태 모두 처리)"""
    try:
        event = json.loads(content)
    except json.JSONDecodeError:
        event = json.loads(base64.b64decode(content))
    if isinstance(event, list):
        event = event[0]
    subject = event["subject"]  # /blobServices/default/containers/uploads/blobs/<name>
    return subject.split("/blobs/", 1)[1]


def extract_audio(src: str, dst: str) -> None:
    subprocess.run(
        ["ffmpeg", "-y", "-loglevel", "error", "-i", src, "-vn", "-ac", "1", "-ar", "16000", "-f", "wav", dst],
        check=True,
    )


def srt_time(ticks: int) -> str:
    ms = ticks // 10_000  # 1 tick = 100ns
    h, ms = divmod(ms, 3_600_000)
    m, ms = divmod(ms, 60_000)
    s, ms = divmod(ms, 1000)
    return f"{h:02}:{m:02}:{s:02},{ms:03}"


def transcribe(wav_path: str) -> list[tuple[int, int, str]]:
    """Speech SDK 연속 인식. Entra ID(Managed Identity) 토큰으로 인증한다."""
    token = cred.get_token("https://cognitiveservices.azure.com/.default").token
    config = speechsdk.SpeechConfig(auth_token=f"aad#{SPEECH_RESOURCE_ID}#{token}", region=SPEECH_REGION)
    config.speech_recognition_language = SPEECH_LANG
    recognizer = speechsdk.SpeechRecognizer(
        speech_config=config, audio_config=speechsdk.audio.AudioConfig(filename=wav_path)
    )

    segments: list[tuple[int, int, str]] = []
    done = threading.Event()
    errors: list[str] = []

    def on_recognized(evt):
        r = evt.result
        if r.reason == speechsdk.ResultReason.RecognizedSpeech and r.text.strip():
            segments.append((r.offset, r.offset + r.duration, r.text.strip()))

    def on_canceled(evt):
        d = evt.cancellation_details
        if d.reason == speechsdk.CancellationReason.Error:
            errors.append(f"{d.error_code}: {d.error_details}")
        done.set()

    recognizer.recognized.connect(on_recognized)
    recognizer.canceled.connect(on_canceled)
    recognizer.session_stopped.connect(lambda _: done.set())
    recognizer.start_continuous_recognition()
    done.wait(timeout=900)
    recognizer.stop_continuous_recognition()
    if errors:
        raise RuntimeError("Speech 인식 오류 " + "; ".join(errors))
    return segments


def to_srt(segments: list[tuple[int, int, str]]) -> str:
    lines = []
    for i, (start, end, text) in enumerate(segments, 1):
        lines += [str(i), f"{srt_time(start)} --> {srt_time(end)}", text, ""]
    return "\n".join(lines)


def process(blob_name: str) -> None:
    blob_svc = BlobServiceClient(ACCOUNT_URL_BLOB, credential=cred)
    db.mark_processing(blob_name, "video", WORKER_NAME)
    t0 = time.time()
    with tempfile.TemporaryDirectory() as tmp:
        src = os.path.join(tmp, "input")
        wav = os.path.join(tmp, "audio.wav")
        with open(src, "wb") as f:
            blob_svc.get_blob_client("uploads", blob_name).download_blob().readinto(f)
        extract_audio(src, wav)
        segments = transcribe(wav)

    srt = to_srt(segments) if segments else ""
    srt_name = os.path.splitext(blob_name)[0] + ".srt"
    blob_svc.get_blob_client(RESULTS_CONTAINER, srt_name).upload_blob(
        srt.encode("utf-8"), overwrite=True,
        content_settings=ContentSettings(content_type="application/x-subrip; charset=utf-8"),
    )
    full_text = " ".join(t for _, _, t in segments) or "(인식된 음성 없음)"
    db.mark_done(blob_name, full_text, srt_name)
    log.info("완료 %s: 자막 %d줄, %.1fs (worker=%s)", blob_name, len(segments), time.time() - t0, WORKER_NAME)


def main() -> int:
    queue = QueueClient(ACCOUNT_URL_QUEUE, QUEUE_NAME, credential=cred)
    msg = next(iter(queue.receive_messages(max_messages=1, visibility_timeout=900)), None)
    if msg is None:
        log.info("큐가 비어 있음. 종료")
        return 0

    blob_name = None
    try:
        blob_name = parse_event(msg.content)
        log.info("처리 시작 %s (dequeue=%d, worker=%s)", blob_name, msg.dequeue_count, WORKER_NAME)
        process(blob_name)
        queue.delete_message(msg)
        return 0
    except Exception as e:  # noqa: BLE001
        log.exception("처리 실패: %s", e)
        if blob_name:
            try:
                db.mark_failed(blob_name, str(e))
            except Exception:  # noqa: BLE001
                log.exception("DB 실패 기록 불가")
        if msg.dequeue_count >= MAX_DEQUEUE:
            # 여러 번 실패한 메시지는 poison 큐로 격리 → 무한 재시도 방지
            poison = QueueClient(ACCOUNT_URL_QUEUE, POISON_QUEUE, credential=cred)
            poison.send_message(msg.content)
            queue.delete_message(msg)
            log.error("poison 큐로 이동: %s", blob_name)
        # 그 외에는 메시지를 지우지 않음 → visibility timeout 이후 다른 실행이 재시도
        return 1


if __name__ == "__main__":
    sys.exit(main())
