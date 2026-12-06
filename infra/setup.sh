#!/usr/bin/env bash
# Azure 리소스 생성 스크립트 (Azure Cloud Shell에서 실행)
#   사용법: bash setup.sh <단계>     단계: base | ai | monitor | sql | apps | job | func | all | pause | resume
#
# 인증 방식: 학교 테넌트(skuniv.ac.kr)의 Entra 디렉터리 객체 한도(50,000) 초과로 Managed Identity를 만들 수 없어,
#           연결 문자열/키를 "Azure 앱 비밀값"(Container Apps secret, Functions 앱 설정)으로만 주입한다.
#           키는 이 스크립트가 Azure에서 직접 조회해 넣으므로 코드/GitHub/화면 어디에도 남지 않는다.
set -euo pipefail

RG=${RG:-rg-mediaproc}
LOC=${LOC:-koreacentral}
SFX=${SFX:-cec10f}
ST=stmedia$SFX                 # Storage 계정 (Blob + Queue)
LAW=law-media                  # Log Analytics
APPI=appi-media                # Application Insights
CAE=cae-media                  # Container Apps 환경
CV=cv-media-$SFX               # AI Vision (F0)
SP=sp-media-$SFX               # Speech (F0)
SQLS=sql-media-$SFX            # SQL 서버
SQLDB=mediadb
SQLADMIN=mediaadmin
FUNC=func-media-$SFX
GHCR=ghcr.io/dlwjddhks
SECRETS=~/.media-secrets       # SQL 접속 문자열 임시 보관 (Cloud Shell 세션 한정, 권한 600)

az config set extension.use_dynamic_install=yes_without_prompt core.only_show_errors=true >/dev/null 2>&1
log() { echo -e "\n\033[1;36m▶ $*\033[0m"; }
st_conn()   { az storage account show-connection-string -g $RG -n $ST --query connectionString -o tsv; }
cv_key()    { az cognitiveservices account keys list -g $RG -n $CV --query key1 -o tsv; }
sp_key()    { az cognitiveservices account keys list -g $RG -n $SP --query key1 -o tsv; }
sql_conn()  { [ -f $SECRETS ] || { echo "SQL 접속 정보가 없습니다. 먼저 'bash setup.sh sql'을 실행하세요."; exit 1; }; cat $SECRETS; }

base() {
  log "Storage 계정 + 컨테이너 + 큐"
  az storage account create -g $RG -n $ST -l $LOC --sku Standard_LRS --kind StorageV2 \
     --min-tls-version TLS1_2 --allow-blob-public-access false -o none
  local conn; conn=$(st_conn)
  for c in uploads results; do az storage container create -n $c --connection-string "$conn" -o none; done
  for q in image-jobs image-jobs-poison video-jobs video-jobs-poison; do az storage queue create -n $q --connection-string "$conn" -o none; done
  # 브라우저 → Blob 직접 업로드(SAS)용 CORS
  az storage cors clear --services b --connection-string "$conn"
  az storage cors add --services b --methods GET PUT OPTIONS HEAD --origins '*' --allowed-headers '*' \
     --exposed-headers '*' --max-age 3600 --connection-string "$conn"
  # 업로드 원본은 7일 후 자동 삭제 (비용 관리)
  az storage account management-policy create -g $RG --account-name $ST -o none --policy '{"rules":[{"name":"expire-uploads","enabled":true,"type":"Lifecycle","definition":{"filters":{"blobTypes":["blockBlob"],"prefixMatch":["uploads/"]},"actions":{"baseBlob":{"delete":{"daysAfterModificationGreaterThan":7}}}}}]}'

  log "Event Grid: BlobCreated → 확장자별 큐 라우팅"
  local stid; stid=$(az storage account show -g $RG -n $ST --query id -o tsv)
  az eventgrid system-topic create -g $RG -n egt-$ST -l $LOC --topic-type Microsoft.Storage.StorageAccounts --source "$stid" -o none
  az eventgrid system-topic event-subscription create -g $RG --system-topic-name egt-$ST -n route-image \
     --endpoint-type storagequeue --endpoint "$stid/queueservices/default/queues/image-jobs" \
     --included-event-types Microsoft.Storage.BlobCreated --subject-begins-with /blobServices/default/containers/uploads/ \
     --advanced-filter subject StringEndsWith .jpg .jpeg .png .bmp .gif .tiff .tif -o none
  az eventgrid system-topic event-subscription create -g $RG --system-topic-name egt-$ST -n route-video \
     --endpoint-type storagequeue --endpoint "$stid/queueservices/default/queues/video-jobs" \
     --included-event-types Microsoft.Storage.BlobCreated --subject-begins-with /blobServices/default/containers/uploads/ \
     --advanced-filter subject StringEndsWith .mp4 .mov .webm .mkv .m4a .mp3 .wav -o none
}

ai() {
  log "AI Vision (F0) / Speech (F0)"
  az cognitiveservices account create -g $RG -n $CV -l $LOC --kind ComputerVision --sku F0 --custom-domain $CV --yes -o none
  az cognitiveservices account create -g $RG -n $SP -l $LOC --kind SpeechServices --sku F0 --custom-domain $SP --yes -o none
}

monitor() {
  log "Log Analytics(일일 수집 한도 0.1GB) + Application Insights"
  az monitor log-analytics workspace create -g $RG -n $LAW -l $LOC --quota 0.1 -o none
  az monitor app-insights component create -g $RG -a $APPI -l $LOC \
     --workspace "$(az monitor log-analytics workspace show -g $RG -n $LAW --query id -o tsv)" -o none
}

sql() {
  log "Azure SQL (서버리스 Free Offer, 무료 한도 도달 시 자동 일시 중지)"
  echo "SQL 관리자($SQLADMIN) 비밀번호를 직접 입력하세요. (8자 이상, 대/소문자·숫자·특수문자 중 3종 이상, '}' 제외)"
  local pw pw2
  read -rs -p "비밀번호: " pw; echo; read -rs -p "비밀번호 확인: " pw2; echo
  [ "$pw" = "$pw2" ] || { echo "비밀번호가 일치하지 않습니다."; exit 1; }
  local me upn; me=$(az ad signed-in-user show --query id -o tsv); upn=$(az ad signed-in-user show --query userPrincipalName -o tsv)
  az sql server create -g $RG -n $SQLS -l $LOC --admin-user $SQLADMIN --admin-password "$pw" \
     --external-admin-principal-type User --external-admin-name "$upn" --external-admin-sid "$me" -o none
  az sql server firewall-rule create -g $RG -s $SQLS -n AllowAzureServices --start-ip-address 0.0.0.0 --end-ip-address 0.0.0.0 -o none
  local myip; myip=$(curl -s https://api.ipify.org)
  az sql server firewall-rule create -g $RG -s $SQLS -n CloudShell --start-ip-address "$myip" --end-ip-address "$myip" -o none
  az sql db create -g $RG -s $SQLS -n $SQLDB -e GeneralPurpose -f Gen5 -c 2 --compute-model Serverless \
     --use-free-limit --free-limit-exhaustion-behavior AutoPause --auto-pause-delay 60 -o none
  umask 077
  printf 'Server=tcp:%s.database.windows.net,1433;Database=%s;Uid=%s;Pwd={%s};Encrypt=yes;TrustServerCertificate=no' \
     $SQLS $SQLDB $SQLADMIN "$pw" > $SECRETS
  log "DB 스키마 생성"
  pip install --user -q pyodbc azure-identity
  python3 "$(dirname "$0")/sql_init.py" "$SQLS.database.windows.net" $SQLDB
}

apps() {
  log "Container Apps 환경 (표준 환경 + Consumption 프로필. Express 모드는 Job 미지원)"
  az containerapp env create -g $RG -n $CAE -l $LOC --environment-mode WorkloadProfiles \
     --logs-workspace-id "$(az monitor log-analytics workspace show -g $RG -n $LAW --query customerId -o tsv)" \
     --logs-workspace-key "$(az monitor log-analytics workspace get-shared-keys -g $RG -n $LAW --query primarySharedKey -o tsv)" -o none

  log "웹: HTTP 동시 요청 기반 자동 확장 (0~5 레플리카)"
  az containerapp create -g $RG -n media-web --environment $CAE --image $GHCR/media-web:latest \
     --target-port 8000 --ingress external --cpu 0.25 --memory 0.5Gi \
     --min-replicas 0 --max-replicas 5 --scale-rule-name http-rule --scale-rule-type http --scale-rule-http-concurrency 10 \
     --secrets storage-conn="$(st_conn)" sql-conn="$(sql_conn)" \
     --env-vars STORAGE_CONNECTION=secretref:storage-conn SQL_CONNECTION=secretref:sql-conn -o none

  job
  echo "웹 주소: https://$(az containerapp show -g $RG -n media-web --query properties.configuration.ingress.fqdn -o tsv)"
}

job() {
  log "영상 작업자: 이벤트 기반 Job, KEDA azure-queue 스케일러 (메시지 1개당 실행 1개, 최대 5개 병렬)"
  az containerapp job create -g $RG -n video-worker --environment $CAE --image $GHCR/media-video-worker:latest \
     --trigger-type Event --replica-timeout 1800 --replica-retry-limit 0 --replica-completion-count 1 --parallelism 1 \
     --min-executions 0 --max-executions 5 --polling-interval 10 --cpu 1 --memory 2Gi \
     --secrets storage-conn="$(st_conn)" sql-conn="$(sql_conn)" speech-key="$(sp_key)" \
     --scale-rule-name queue-rule --scale-rule-type azure-queue \
     --scale-rule-metadata queueName=video-jobs queueLength=1 --scale-rule-auth connection=storage-conn \
     --env-vars STORAGE_CONNECTION=secretref:storage-conn SQL_CONNECTION=secretref:sql-conn SPEECH_KEY=secretref:speech-key \
       SPEECH_REGION=$LOC SPEECH_LANG=ko-KR -o none
}

funcapp() {
  log "Function App (Flex Consumption, Python 3.12)"
  az functionapp show -g $RG -n $FUNC -o none 2>/dev/null || az functionapp create -g $RG -n $FUNC --storage-account $ST --flexconsumption-location $LOC \
     --runtime python --runtime-version 3.12 --instance-memory 2048 \
     --deployment-storage-auth-type StorageAccountConnectionString --app-insights $APPI -o none
  az functionapp config appsettings set -g $RG -n $FUNC -o none --settings \
     JobsStorage="$(st_conn)" SQL_CONNECTION="$(sql_conn)" VISION_KEY="$(cv_key)" \
     VISION_ENDPOINT="https://$CV.cognitiveservices.azure.com"
  log "코드 배포 (원격 빌드)"
  local dir; dir=$(cd "$(dirname "$0")/.." && pwd)
  cp "$dir/common/db.py" "$dir/functions/db.py"
  (cd "$dir/functions" && command func azure functionapp publish $FUNC --python)
}

# 작업 중단/재개 (유휴 시 과금·오작동 방지용)
pause() {
  log "일시 정지: Functions 중지, 웹 외부 접속 차단, 영상 작업자 실행 0, Event Grid 라우팅 해제"
  az functionapp stop -g $RG -n $FUNC
  az containerapp ingress disable -g $RG -n media-web -o none
  az containerapp job update -g $RG -n video-worker --max-executions 0 -o none
  for s in route-image route-video; do az eventgrid system-topic event-subscription delete -g $RG --system-topic-name egt-$ST -n $s -y 2>/dev/null || true; done
}

resume() {
  log "재개: Event Grid 라우팅, 영상 작업자, 웹 외부 접속, Functions"
  local stid; stid=$(az storage account show -g $RG -n $ST --query id -o tsv)
  az eventgrid system-topic event-subscription create -g $RG --system-topic-name egt-$ST -n route-image \
     --endpoint-type storagequeue --endpoint "$stid/queueservices/default/queues/image-jobs" \
     --included-event-types Microsoft.Storage.BlobCreated --subject-begins-with /blobServices/default/containers/uploads/ \
     --advanced-filter subject StringEndsWith .jpg .jpeg .png .bmp .gif .tiff .tif -o none
  az eventgrid system-topic event-subscription create -g $RG --system-topic-name egt-$ST -n route-video \
     --endpoint-type storagequeue --endpoint "$stid/queueservices/default/queues/video-jobs" \
     --included-event-types Microsoft.Storage.BlobCreated --subject-begins-with /blobServices/default/containers/uploads/ \
     --advanced-filter subject StringEndsWith .mp4 .mov .webm .mkv .m4a .mp3 .wav -o none
  az containerapp job update -g $RG -n video-worker --max-executions 5 -o none
  az containerapp ingress enable -g $RG -n media-web --type external --target-port 8000 -o none
  az functionapp start -g $RG -n $FUNC
  echo "웹 주소: https://$(az containerapp show -g $RG -n media-web --query properties.configuration.ingress.fqdn -o tsv)"
}

case "${1:-all}" in
  base) base ;; ai) ai ;; monitor) monitor ;; sql) sql ;; apps) apps ;; job) job ;; func) funcapp ;; pause) pause ;; resume) resume ;;
  all) base; ai; monitor; sql; apps; funcapp ;;
  *) echo "알 수 없는 단계: $1"; exit 1 ;;
esac
log "완료: ${1:-all}"
