# Azure Media Pipeline

이벤트 기반 서버리스 멀티미디어 자동 분석 서비스 (클라우드 컴퓨팅 텀 프로젝트)

- **이미지** 업로드 → 텍스트 추출 (Azure AI Vision OCR)
- **영상** 업로드 → 자동 자막 SRT 생성 (ffmpeg + Azure AI Speech)

## 아키텍처

```
브라우저 ──(SAS 발급 요청)──▶ [Container Apps: media-web]  (HTTP 기반 0~5 레플리카 자동 확장)
   │                                   │  Azure SQL (Serverless Free, 자동 일시 중지)
   └──(SAS로 직접 PUT)──▶ [Blob Storage: uploads]
                                   │ BlobCreated
                                   ▼
                           [Event Grid 시스템 토픽]  ── 확장자별 라우팅
                         ┌─────────┴──────────┐
                         ▼                    ▼
                 [Queue: image-jobs]    [Queue: video-jobs]          ← 부하 평준화 / 장애 시 메시지 보관
                         ▼                    ▼
            [Azure Functions (Flex)]   [Container Apps Job + KEDA]   ← 큐 길이에 따라 0~N 자동 확장
              AI Vision OCR              ffmpeg → AI Speech → SRT
                         └──────┬─────────────┘
                                ▼
                  Azure SQL (결과) · Blob results (SRT)
                  실패 3회 → *-poison 큐로 격리

모니터링: Application Insights / Log Analytics / Azure Monitor
인증: 연결 문자열·키는 Azure 앱 비밀값(Container Apps secret, Functions 앱 설정)으로만 주입 (코드·GitHub에 키 없음)
      ※ 학교 테넌트 Entra 디렉터리 객체 한도(50,000) 초과로 Managed Identity 생성 불가 → 비밀값 방식으로 대체
부하 테스트: Azure VM (B1s)에서 vm/loadgen.py 실행
```

## 디렉터리

| 경로 | 내용 | 실행 위치 |
|---|---|---|
| `web/` | FastAPI 포털 (SAS 발급, 결과 조회, 자막 플레이어) | Azure Container Apps |
| `video-worker/` | 영상 → 자막 작업자 | Azure Container Apps Job (이벤트 트리거) |
| `functions/` | 이미지 OCR 큐 트리거 함수 | Azure Functions (Flex Consumption) |
| `common/db.py` | SQL 접속(Managed Identity 토큰) 공용 코드 | |
| `infra/` | 리소스 생성 스크립트 (`bash infra/setup.sh <단계>`) | Azure Cloud Shell |
| `vm/` | 부하 생성기 | Azure VM |
| `.github/workflows/` | 컨테이너 이미지 빌드 → ghcr.io | GitHub Actions |
