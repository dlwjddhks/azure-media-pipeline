"""부하 생성기 (Azure VM에서 실행): 웹 API로 SAS를 받아 파일을 동시에 대량 업로드한다.
탄력성 테스트 시 큐 길이 증가 → 작업자 자동 확장(Scale-out) → 처리 후 0으로 축소(Scale-in)를 관찰한다.

사용법:
  python3 loadgen.py --url https://<웹주소> --dir ./samples --count 30 --concurrency 10
"""
import argparse
import concurrent.futures as cf
import itertools
import mimetypes
import os
import time

import requests


def upload_one(base: str, path: str, idx: int) -> tuple[str, float, str]:
    name = f"load{idx:03d}_{os.path.basename(path)}"
    size = os.path.getsize(path)
    t0 = time.time()
    r = requests.post(f"{base}/api/uploads", json={"file_name": name, "size": size}, timeout=120)
    r.raise_for_status()
    url = r.json()["upload_url"]
    with open(path, "rb") as f:
        put = requests.put(url, data=f, timeout=300, headers={
            "x-ms-blob-type": "BlockBlob",
            "Content-Type": mimetypes.guess_type(path)[0] or "application/octet-stream"})
    put.raise_for_status()
    return name, time.time() - t0, r.json()["job_id"]


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--url", required=True)
    p.add_argument("--dir", required=True)
    p.add_argument("--count", type=int, default=20)
    p.add_argument("--concurrency", type=int, default=10)
    a = p.parse_args()

    files = sorted(os.path.join(a.dir, f) for f in os.listdir(a.dir) if not f.startswith("."))
    if not files:
        raise SystemExit("업로드할 샘플 파일이 없습니다.")
    base = a.url.rstrip("/")
    jobs = list(zip(range(1, a.count + 1), itertools.cycle(files)))

    print(f"[시작] {time.strftime('%H:%M:%S')} | 파일 {a.count}개, 동시 {a.concurrency}")
    t0 = time.time()
    ok = fail = 0
    with cf.ThreadPoolExecutor(a.concurrency) as ex:
        futs = {ex.submit(upload_one, base, f, i): i for i, f in jobs}
        for fut in cf.as_completed(futs):
            try:
                name, sec, _ = fut.result()
                ok += 1
                print(f"  ✅ {name} ({sec:.1f}s)")
            except Exception as e:  # noqa: BLE001
                fail += 1
                print(f"  ❌ #{futs[fut]}: {e}")
    print(f"[종료] {time.strftime('%H:%M:%S')} | 성공 {ok}, 실패 {fail}, 총 {time.time() - t0:.1f}s")


if __name__ == "__main__":
    main()
