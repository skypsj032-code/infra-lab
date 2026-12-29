#!/usr/bin/env bash
set -euo pipefail

# 인프라 랩 장애 재현 훈련 스크립트 (3종)
# 서브커맨드:
#   db-down        DB 강제 종료 -> /ready 503 확인 -> 재기동 -> RTO 측정
#   rate-limit     버스트 요청 유발 -> Nginx 429 응답 확인
#   data-recovery  백업 -> 데이터 삭제 -> 복구 -> RTO/RPO 측정
#
# 환경변수(선택):
#   BASE_URL=https://localhost   (기본값)
#   CURL_INSECURE=1              (기본값: 자체 서명 TLS 허용, 0으로 비활성화)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
ENV_FILE="${ENV_FILE:-${PROJECT_DIR}/.env}"
BASE_URL="${BASE_URL:-https://localhost}"
CURL_INSECURE="${CURL_INSECURE:-1}"

CURL_OPTS=(-sS)
if [[ "${CURL_INSECURE}" == "1" ]]; then
  CURL_OPTS+=(-k)
fi

usage() {
  cat <<'EOF'
사용법: bash scripts/drill.sh <서브커맨드>

서브커맨드:
  db-down        DB 컨테이너 강제 중지 후 재기동 및 RTO(초) 측정
  rate-limit     버스트 요청을 보내 Rate Limit(429) 동작 확인
  data-recovery  테스트 항목 백업 -> 삭제 -> 복구 및 RTO/RPO 측정
EOF
}

http_code() {
  local url="$1"
  curl "${CURL_OPTS[@]}" -o /dev/null -w "%{http_code}" --max-time 5 "${url}" || echo "000"
}

drill_db_down() {
  echo "=== [훈련 1] DB 강제 종료 및 복구 (RTO 측정) ==="
  local pre_code
  pre_code="$(http_code "${BASE_URL}/ready")"
  echo "[INFO] 훈련 전 /ready 상태: HTTP ${pre_code}"
  if [[ "${pre_code}" != "200" ]]; then
    echo "[ERROR] 훈련 시작 전 /ready가 200이 아닙니다. 스택 상태를 먼저 확인하세요." >&2
    exit 1
  fi

  local stop_ts start_ts end_ts rto code
  stop_ts="$(date +%s)"
  echo "[INFO] $(date '+%F %T') DB 컨테이너 강제 종료 (docker compose stop db)"
  (cd "${PROJECT_DIR}" && docker compose stop db)

  sleep 2
  code="$(http_code "${BASE_URL}/ready")"
  echo "[INFO] 종료 후 /ready 상태: HTTP ${code} (기대값: 503)"

  start_ts="$(date +%s)"
  echo "[INFO] $(date '+%F %T') DB 컨테이너 재기동 (docker compose start db)"
  (cd "${PROJECT_DIR}" && docker compose start db)

  echo "[INFO] /ready 200 복구 대기 중 (최대 60초)..."
  local recovered=0
  for _ in $(seq 1 60); do
    code="$(http_code "${BASE_URL}/ready")"
    if [[ "${code}" == "200" ]]; then
      recovered=1
      break
    fi
    sleep 1
  done

  if [[ "${recovered}" -ne 1 ]]; then
    echo "[FAIL] 60초 내 /ready가 200으로 복구되지 않았습니다. 마지막 코드: HTTP ${code}" >&2
    exit 1
  fi

  end_ts="$(date +%s)"
  rto=$((end_ts - start_ts))
  local total_downtime=$((end_ts - stop_ts))
  echo "[OK] 복구 완료: /ready HTTP 200"
  echo "[RESULT] 재기동 기준 RTO: ${rto}초 / 전체 중단 시간: ${total_downtime}초"
}

drill_rate_limit() {
  echo "=== [훈련 2] Rate Limit 유발 (429 확인) ==="
  local total_requests="${RATE_LIMIT_REQUESTS:-60}"
  local tmp_codes
  tmp_codes="$(mktemp)"
  trap 'rm -f "${tmp_codes}"' RETURN

  echo "[INFO] ${BASE_URL}/health 로 동시 버스트 요청 ${total_requests}건 전송 중..."
  local pids=()
  for _ in $(seq 1 "${total_requests}"); do
    (
      curl "${CURL_OPTS[@]}" -o /dev/null -w "%{http_code}\n" --max-time 5 "${BASE_URL}/health" || echo "000"
    ) >> "${tmp_codes}" &
    pids+=("$!")
  done
  for pid in "${pids[@]}"; do
    wait "${pid}"
  done

  local count_200 count_429 count_other
  count_200="$(grep -c '^200$' "${tmp_codes}" || true)"
  count_429="$(grep -c '^429$' "${tmp_codes}" || true)"
  count_other="$(grep -vcE '^(200|429)$' "${tmp_codes}" || true)"

  echo "[RESULT] 응답 요약: 200=${count_200}건, 429=${count_429}건, 기타=${count_other}건"
  if [[ "${count_429}" -gt 0 ]]; then
    echo "[OK] Rate Limit(429) 동작 확인 성공"
  else
    echo "[FAIL] 429 응답이 감지되지 않았습니다. Nginx limit_req 설정과 요청 수를 확인하세요." >&2
    exit 1
  fi
}

drill_data_recovery() {
  echo "=== [훈련 3] 데이터 삭제 후 복구 (RTO/RPO 측정) ==="
  if [[ ! -f "${ENV_FILE}" ]]; then
    echo "[ERROR] .env 파일을 찾을 수 없습니다: ${ENV_FILE}" >&2
    exit 1
  fi
  set -a
  # shellcheck disable=SC1090
  source "${ENV_FILE}"
  set +a

  local backup_dir="${BACKUP_DIR:-${PROJECT_DIR}/backups}"
  if [[ "${backup_dir}" != /* ]]; then
    backup_dir="${PROJECT_DIR}/${backup_dir#./}"
  fi

  local marker_name="dr-drill-$(date +%Y%m%d%H%M%S)"
  echo "[INFO] 1) 테스트 항목 생성: ${marker_name}"
  local created_json item_id
  created_json="$(curl "${CURL_OPTS[@]}" -X POST "${BASE_URL}/items" \
    -H "Content-Type: application/json" \
    -d "{\"name\":\"${marker_name}\"}")"
  item_id="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])' <<< "${created_json}")"
  echo "[OK] 생성 완료: id=${item_id}"

  echo "[INFO] 2) 복구 기준 백업 실행"
  bash "${SCRIPT_DIR}/backup.sh"
  local backup_file
  backup_file="$(ls -1t "${backup_dir}"/pg_"${POSTGRES_DB}"_*.sql.gz | head -n 1)"
  echo "[INFO] 사용할 백업 파일: ${backup_file}"

  echo "[INFO] 3) 데이터 삭제 시뮬레이션 (DELETE /items/${item_id})"
  curl "${CURL_OPTS[@]}" -f -X DELETE "${BASE_URL}/items/${item_id}" > /dev/null
  local deleted_check
  deleted_check="$(curl "${CURL_OPTS[@]}" "${BASE_URL}/items" | grep -c "${marker_name}" || true)"
  echo "[INFO] 삭제 후 항목 검색 건수: ${deleted_check} (기대값: 0)"

  echo "[INFO] 4) 백업 복구 시작 (RTO 측정)"
  local restore_start restore_end rto
  restore_start="$(date +%s)"
  bash "${SCRIPT_DIR}/restore.sh" "${backup_file}" --yes
  restore_end="$(date +%s)"
  rto=$((restore_end - restore_start))

  echo "[INFO] 5) 복구 데이터 정합성 확인 (RPO 평가)"
  local restored_check
  restored_check="$(curl "${CURL_OPTS[@]}" "${BASE_URL}/items" | grep -c "${marker_name}" || true)"
  local ready_code
  ready_code="$(http_code "${BASE_URL}/ready")"

  echo "[RESULT] 복구 후 /ready: HTTP ${ready_code}, '${marker_name}' 확인 건수: ${restored_check}"
  echo "[RESULT] 측정 RTO: ${rto}초 / 백업 기준 RPO 손실: $([[ "${restored_check}" -ge 1 ]] && echo '0건' || echo '손실 발생')"

  if [[ "${restored_check}" -lt 1 || "${ready_code}" != "200" ]]; then
    echo "[FAIL] 복구 검증에 실패했습니다." >&2
    exit 1
  fi
  echo "[OK] 데이터 삭제 후 복구 훈련 완료"
}

if [[ $# -lt 1 ]]; then
  usage >&2
  exit 1
fi

case "$1" in
  db-down)
    drill_db_down
    ;;
  rate-limit)
    drill_rate_limit
    ;;
  data-recovery)
    drill_data_recovery
    ;;
  -h|--help)
    usage
    ;;
  *)
    echo "[ERROR] 알 수 없는 서브커맨드: $1" >&2
    usage >&2
    exit 1
    ;;
esac
