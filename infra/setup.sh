#!/usr/bin/env bash
# Azure 리소스 생성 스크립트 (Azure Cloud Shell에서 실행)
#   사용법: bash setup.sh <단계>     단계: base | ai | sql | apps | func | monitor | all
# 모든 서비스 간 인증은 사용자 할당 Managed Identity(id-media) 하나로 처리한다. 키/비밀번호를 코드에 두지 않는다.
set -euo pipefail

RG=${RG:-rg-mediaproc}
LOC=${LOC:-koreacentral}
SFX=${SFX:-cec10f}
ST=stmedia$SFX                 # Storage 계정 (Blob + Queue)
UAMI=id-media                  # Managed Identity
LAW=law-media                  # Log Analytics
APPI=appi-media                # Application Insights
CAE=cae-media                  # Container Apps 환경
CV=cv-media-$SFX               # AI Vision (F0)
SP=sp-media-$SFX               # Speech (F0)
SQLS=sql-media-$SFX            # SQL 서버
SQLDB=mediadb
FUNC=func-media-$SFX
GHCR=ghcr.io/dlwjddhks

az config set extension.use_dynamic_install=yes_without_prompt core.only_show_errors=true >/dev/null
log() { echo -e "\n\033[1;36m▶ $*\033[0m"; }
uami_id()     { az identity show -g $RG -n $UAMI --query id -o tsv; }
uami_client() { az identity show -g $RG -n $UAMI --query clientId -o tsv; }
uami_pid()    { az identity show -g $RG -n $UAMI --query principalId -o tsv; }
role() { az role assignment create --assignee-object-id "$1" --assignee-principal-type "$2" --role "$3" --scope "$4" -o none 2>/dev/null || true; }

base() {
  log "Managed Identity"
  az identity create -g $RG -n $UAMI -l $LOC -o none

  log "Storage 계정 + 컨테이너 + 큐"
  az storage account create -g $RG -n $ST -l $LOC --sku Standard_LRS --kind StorageV2 \
     --min-tls-version TLS1_2 --allow-blob-public-access false -o none
  local key; key=$(az storage account keys list -g $RG -n $ST --query [0].value -o tsv)
  for c in uploads results; do az storage container create -n $c --account-name $ST --account-key "$key" -o none; done
  for q in image-jobs image-jobs-poison video-jobs video-jobs-poison; do az storage queue create -n $q --account-name $ST --account-key "$key" -o none; done
  # 브라우저 → Blob 직접 업로드(SAS)용 CORS
  az storage cors clear --services b --account-name $ST --account-key "$key"
  az storage cors add --services b --methods GET PUT OPTIONS HEAD --origins '*' --allowed-headers '*' \
     --exposed-headers '*' --max-age 3600 --account-name $ST --account-key "$key"
  # 업로드 원본은 7일 후 자동 삭제 (비용 관리)
  az storage account management-policy create -g $RG --account-name $ST -o none --policy '{"rules":[{"name":"expire-uploads","enabled":true,"type":"Lifecycle","definition":{"filters":{"blobTypes":["blockBlob"],"prefixMatch":["uploads/"]},"actions":{"baseBlob":{"delete":{"daysAfterModificationGreaterThan":7}}}}}]}'

  log "Storage 역할 부여 (Managed Identity, 현재 사용자)"
  local stid me; stid=$(az storage account show -g $RG -n $ST --query id -o tsv); me=$(az ad signed-in-user show --query id -o tsv)
  for r in "Storage Blob Data Owner" "Storage Queue Data Contributor" "Storage Table Data Contributor"; do
    role "$(uami_pid)" ServicePrincipal "$r" "$stid"; role "$me" User "$r" "$stid"; done

  log "Event Grid: BlobCreated → 확장자별 큐 라우팅"
  az eventgrid system-topic create -g $RG -n egt-$ST -l $LOC --topic-type Microsoft.Storage.StorageAccounts --source "$stid" -o none
  az eventgrid system-topic event-subscription create -g $RG --system-topic-name egt-$ST -n route-image \
     --endpoint-type storagequeue --endpoint "$stid/queueservices/default/queues/image-jobs" \
     --included-event-types Microsoft.Storage.BlobCreated --subject-begins-with /blobServices/default/containers/uploads/ \
     --advanced-filter subject StringEndsWith .jpg .jpeg .png .bmp .gif .tiff .tif .JPG .JPEG .PNG -o none
  az eventgrid system-topic event-subscription create -g $RG --system-topic-name egt-$ST -n route-video \
     --endpoint-type storagequeue --endpoint "$stid/queueservices/default/queues/video-jobs" \
     --included-event-types Microsoft.Storage.BlobCreated --subject-begins-with /blobServices/default/containers/uploads/ \
     --advanced-filter subject StringEndsWith .mp4 .mov .webm .mkv .m4a .mp3 .wav .MP4 .MOV -o none
}

ai() {
  log "AI Vision (F0) / Speech (F0) - Entra ID 인증용 사용자 지정 도메인"
  az cognitiveservices account create -g $RG -n $CV -l $LOC --kind ComputerVision --sku F0 --custom-domain $CV --yes -o none
  az cognitiveservices account create -g $RG -n $SP -l $LOC --kind SpeechServices --sku F0 --custom-domain $SP --yes -o none
  for a in $CV $SP; do
    role "$(uami_pid)" ServicePrincipal "Cognitive Services User" "$(az cognitiveservices account show -g $RG -n $a --query id -o tsv)"
  done
}

sql() {
  log "Azure SQL (Entra ID 전용 인증, 서버리스 Free Offer, 한도 도달 시 자동 일시 중지)"
  local me upn; me=$(az ad signed-in-user show --query id -o tsv); upn=$(az ad signed-in-user show --query userPrincipalName -o tsv)
  az sql server create -g $RG -n $SQLS -l $LOC --enable-ad-only-auth \
     --external-admin-principal-type User --external-admin-name "$upn" --external-admin-sid "$me" -o none
  az sql server firewall-rule create -g $RG -s $SQLS -n AllowAzureServices --start-ip-address 0.0.0.0 --end-ip-address 0.0.0.0 -o none
  local myip; myip=$(curl -s https://api.ipify.org)
  az sql server firewall-rule create -g $RG -s $SQLS -n CloudShell --start-ip-address "$myip" --end-ip-address "$myip" -o none
  az sql db create -g $RG -s $SQLS -n $SQLDB -e GeneralPurpose -f Gen5 -c 2 --compute-model Serverless \
     --use-free-limit --free-limit-exhaustion-behavior AutoPause --auto-pause-delay 60 -o none
  log "DB 스키마 + Managed Identity 사용자 생성"
  pip install --user -q pyodbc azure-identity
  python3 "$(dirname "$0")/sql_init.py" "$SQLS.database.windows.net" $SQLDB $UAMI
}

monitor() {
  log "Log Analytics(일일 수집 한도 0.1GB) + Application Insights"
  az monitor log-analytics workspace create -g $RG -n $LAW -l $LOC --quota 0.1 -o none
  az monitor app-insights component create -g $RG -a $APPI -l $LOC \
     --workspace "$(az monitor log-analytics workspace show -g $RG -n $LAW --query id -o tsv)" -o none
}

apps() {
  local env_vars="STORAGE_ACCOUNT=$ST SQL_SERVER=$SQLS.database.windows.net SQL_DB=$SQLDB AZURE_CLIENT_ID=$(uami_client)"
  log "Container Apps 환경 (소비 플랜)"
  az containerapp env create -g $RG -n $CAE -l $LOC \
     --logs-workspace-id "$(az monitor log-analytics workspace show -g $RG -n $LAW --query customerId -o tsv)" \
     --logs-workspace-key "$(az monitor log-analytics workspace get-shared-keys -g $RG -n $LAW --query primarySharedKey -o tsv)" -o none

  log "웹: HTTP 동시 요청 기반 자동 확장 (0~5 레플리카)"
  az containerapp create -g $RG -n media-web --environment $CAE --image $GHCR/media-web:latest \
     --target-port 8000 --ingress external --cpu 0.25 --memory 0.5Gi \
     --min-replicas 0 --max-replicas 5 --scale-rule-name http-rule --scale-rule-type http --scale-rule-http-concurrency 10 \
     --user-assigned "$(uami_id)" --env-vars $env_vars -o none

  log "영상 작업자: 이벤트 기반 Job, KEDA azure-queue 스케일러 (큐 메시지 1개당 실행 1개, 최대 5개 병렬)"
  az containerapp job create -g $RG -n video-worker --environment $CAE --image $GHCR/media-video-worker:latest \
     --trigger-type Event --replica-timeout 1800 --replica-retry-limit 0 --replica-completion-count 1 --parallelism 1 \
     --min-executions 0 --max-executions 5 --polling-interval 10 --cpu 1 --memory 2Gi \
     --scale-rule-name queue-rule --scale-rule-type azure-queue \
     --scale-rule-metadata accountName=$ST queueName=video-jobs queueLength=1 \
     --scale-rule-identity "$(uami_id)" --mi-user-assigned "$(uami_id)" \
     --env-vars $env_vars SPEECH_REGION=$LOC SPEECH_LANG=ko-KR \
       SPEECH_RESOURCE_ID="$(az cognitiveservices account show -g $RG -n $SP --query id -o tsv)" -o none
  echo "웹 주소: https://$(az containerapp show -g $RG -n media-web --query properties.configuration.ingress.fqdn -o tsv)"
}

func() {
  log "Function App (Flex Consumption, Python 3.12, Managed Identity)"
  az functionapp create -g $RG -n $FUNC --storage-account $ST --flexconsumption-location $LOC \
     --runtime python --runtime-version 3.12 --instance-memory 2048 \
     --deployment-storage-auth-type UserAssignedIdentity --deployment-storage-auth-value "$(uami_id)" \
     --app-insights $APPI -o none
  az functionapp identity assign -g $RG -n $FUNC --identities "$(uami_id)" -o none
  az functionapp config appsettings set -g $RG -n $FUNC -o none --settings \
     STORAGE_ACCOUNT=$ST SQL_SERVER=$SQLS.database.windows.net SQL_DB=$SQLDB AZURE_CLIENT_ID="$(uami_client)" \
     VISION_ENDPOINT="https://$CV.cognitiveservices.azure.com" \
     JobsStorage__queueServiceUri="https://$ST.queue.core.windows.net" \
     JobsStorage__credential=managedidentity JobsStorage__clientId="$(uami_client)"
  log "코드 배포 (원격 빌드)"
  local dir; dir=$(dirname "$0")/..
  cp "$dir/common/db.py" "$dir/functions/db.py"
  (cd "$dir/functions" && func azure functionapp publish $FUNC --python)
}

case "${1:-all}" in
  base) base ;; ai) ai ;; sql) sql ;; monitor) monitor ;; apps) apps ;; func) func ;;
  all) base; ai; sql; monitor; apps; func ;;
  *) echo "알 수 없는 단계: $1"; exit 1 ;;
esac
log "완료: ${1:-all}"
