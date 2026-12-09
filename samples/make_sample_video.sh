#!/usr/bin/env bash
# 테스트용 한국어 음성 영상 생성 (Cloud Shell에서 실행)
# Azure Speech TTS(F0 무료 한도 내)로 한국어 음성을 만들고, ffmpeg가 있으면 이미지와 합쳐 mp4로 만든다.
set -euo pipefail
RG=${RG:-rg-mediaproc}; SP=${SP:-sp-media-cec10f}; LOC=${LOC:-koreacentral}
cd "$(dirname "$0")"
KEY=$(az cognitiveservices account keys list -g $RG -n $SP --query key1 -o tsv)

cat > /tmp/tts.xml <<'XML'
<speak version="1.0" xml:lang="ko-KR"><voice name="ko-KR-SunHiNeural">
안녕하세요. 클라우드 컴퓨팅 텀 프로젝트 시연 영상입니다.
이 서비스는 사용자가 영상을 업로드하면 이벤트 그리드가 이를 감지하고, 스토리지 큐에 작업을 넣습니다.
그러면 컨테이너 앱 작업자가 자동으로 늘어나서 음성을 인식하고, 자막 파일을 만들어 줍니다.
처리가 끝나면 작업자는 다시 0개로 줄어들어, 사용하지 않을 때는 비용이 거의 들지 않습니다.
</voice></speak>
XML

curl -sf -X POST "https://$LOC.tts.speech.microsoft.com/cognitiveservices/v1" \
  -H "Ocp-Apim-Subscription-Key: $KEY" -H "Content-Type: application/ssml+xml" \
  -H "X-Microsoft-OutputFormat: riff-16khz-16bit-mono-pcm" -H "User-Agent: media-sample" \
  --data-binary @/tmp/tts.xml -o sample_speech.wav
echo "음성 생성: sample_speech.wav ($(du -h sample_speech.wav | cut -f1))"

FFMPEG=$(command -v ffmpeg || true)
if [ -z "$FFMPEG" ]; then  # Cloud Shell에는 ffmpeg가 없으므로 정적 바이너리 패키지 사용
  pip install --user -q imageio-ffmpeg && FFMPEG=$(python3 -c "import imageio_ffmpeg; print(imageio_ffmpeg.get_ffmpeg_exe())")
fi
if [ -n "$FFMPEG" ]; then
  "$FFMPEG" -y -loglevel error -loop 1 -i sample_ocr.png -i sample_speech.wav \
    -c:v libx264 -tune stillimage -pix_fmt yuv420p -vf scale=1280:-2 -c:a aac -b:a 96k -shortest sample_video.mp4
  echo "영상 생성: sample_video.mp4 ($(du -h sample_video.mp4 | cut -f1))"
else
  echo "ffmpeg 없음 → sample_speech.wav 를 그대로 사용하세요."
fi
