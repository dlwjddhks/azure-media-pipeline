#!/usr/bin/env bash
# 장애 복원력 테스트 (Cloud Shell에서 실행)
#   bash infra/fault_test.sh stop    # 1) 영상 작업자 중지 → 2) 영상 업로드 → 3) 큐에 보관된 메시지 확인
#   bash infra/fault_test.sh start   # 4) 작업자 재개 → 5) 큐가 비워질 때까지 관찰
set -uo pipefail
RG=rg-mediaproc; ST=stmediacec10f; JOB=video-worker
URL=https://media-web.redgrass-90895fd0.koreacentral.azurecontainerapps.io
cd "$(dirname "$0")/.."
C=$(az storage account show-connection-string -g $RG -n $ST -o tsv 2>/dev/null)
qlen() { az storage message peek -q video-jobs --num-messages 32 --connection-string "$C" --query 'length(@)' -o tsv 2>/dev/null; }
ts() { date -u +%T; }

case "${1:-}" in
  stop)
    echo "[1] $(ts) 영상 작업자 중지 (max-executions=0)"
    az containerapp job update -g $RG -n $JOB --max-executions 0 -o none
    mkdir -p ~/vonly && cp samples/sample_video.mp4 ~/vonly/ 2>/dev/null || bash samples/make_sample_video.sh >/dev/null && cp samples/sample_video.mp4 ~/vonly/
    echo "[2] $(ts) 작업자 중지 상태에서 영상 3개 업로드"
    python3 vm/loadgen.py --url $URL --dir ~/vonly --count 3 --concurrency 3
    sleep 30
    echo "[3] $(ts) video-jobs 큐에 보관된 메시지 수: $(qlen)  (작업자 없음 → 처리되지 않고 큐에 대기)"
    ;;
  start)
    echo "[4] $(ts) 영상 작업자 재개 (max-executions=5)"
    az containerapp job update -g $RG -n $JOB --max-executions 5 -o none
    for i in $(seq 1 18); do
      n=$(qlen); echo "    $(ts) 큐 대기 메시지: $n"
      [ "$n" = "0" ] && break
      sleep 10
    done
    echo "[5] $(ts) 큐가 비워짐 → 중지 기간에 쌓인 작업을 작업자들이 모두 가져가 처리 시작 (완료 여부는 웹 처리 현황에서 확인)"
    ;;
  *) echo "사용법: bash infra/fault_test.sh stop|start" ;;
esac
