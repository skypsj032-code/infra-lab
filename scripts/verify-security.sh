#!/usr/bin/env bash
set -euo pipefail

# infra-lab 보안·TLS·망분리 자동 점검 스크립트 (WSL2/Ubuntu)
# 사용법:
#   bash scripts/verify-security.sh
# 선택 환경변수:
#   HTTP_URL=http://localhost
#   HTTPS_URL=https://localhost
#   RATE_LIMIT_REQUESTS=40

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_DIR}"

HTTP_URL="${HTTP_URL:-http://localhost}"
HTTPS_URL="${HTTPS_URL:-https://localhost}"
RATE_LIMIT_REQUESTS="${RATE_LIMIT_REQUESTS:-40}"

PASS_COUNT=0
FAIL_COUNT=0
WARN_COUNT=0

pass() {
  echo "[PASS] $1"
  PASS_COUNT=$((PASS_COUNT + 1))
}

fail() {
  echo "[FAIL] $1"
  FAIL_COUNT=$((FAIL_COUNT + 1))
}

warn() {
  echo "[WARN] $1"
  WARN_COUNT=$((WARN_COUNT + 1))
}

section() {
  echo ""
  echo "== $1 =="
}

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    warn "필수 명령 '$1'을 찾을 수 없습니다."
    return 1
  fi
  return 0
}

# 1) HTTP -> HTTPS 301 리다이렉트 확인
section "1. HTTP -> HTTPS 301 리다이렉트"
if require_cmd curl; then
  HTTP_HEADERS="$(curl -sS -o /dev/null -D - --max-time 5 "${HTTP_URL}/health" 2>/dev/null || true)"
  HTTP_CODE="$(printf '%s\n' "${HTTP_HEADERS}" | awk 'toupper($1) ~ /^HTTP\// {code=$2} END {print code}')"
  LOCATION_HDR="$(printf '%s\n' "${HTTP_HEADERS}" | awk 'tolower($1)=="location:" {sub(/\r$/,"",$2); print $2; exit}')"

  if [[ "${HTTP_CODE}" == "301" && "${LOCATION_HDR}" == https://* ]]; then
    pass "HTTP 요청이 HTTPS로 301 리다이렉트됨 (${LOCATION_HDR})"
  else
    fail "HTTP->HTTPS 301 확인 실패 (status=${HTTP_CODE:-none}, location=${LOCATION_HDR:-none})"
  fi
fi

# 2) HTTPS 응답 및 보안 헤더 존재 여부 확인
section "2. HTTPS 응답 및 보안 헤더"
if require_cmd curl; then
  HTTPS_HEADERS="$(curl -k -sS -o /dev/null -D - --max-time 5 "${HTTPS_URL}/health" 2>/dev/null || true)"
  HTTPS_CODE="$(printf '%s\n' "${HTTPS_HEADERS}" | awk 'toupper($1) ~ /^HTTP\// {code=$2} END {print code}')"

  if [[ "${HTTPS_CODE}" == "200" ]]; then
    pass "HTTPS /health 응답 200 확인"
  else
    fail "HTTPS /health 응답 실패 (status=${HTTPS_CODE:-none})"
  fi

  check_header() {
    local header_name="$1"
    local expected_substr="$2"
    local line
    line="$(printf '%s\n' "${HTTPS_HEADERS}" | tr -d '\r' | grep -i "^${header_name}:" | head -n1 || true)"
    if [[ -n "${line}" ]] && printf '%s\n' "${line}" | grep -iq "${expected_substr}"; then
      pass "보안 헤더 확인: ${line}"
    else
      fail "보안 헤더 누락/불일치: ${header_name} (기대값 포함: ${expected_substr})"
    fi
  }

  check_header "Strict-Transport-Security" "max-age="
  check_header "X-Content-Type-Options" "nosniff"
  check_header "X-Frame-Options" "DENY"
  check_header "Referrer-Policy" "no-referrer"
  check_header "Content-Security-Policy" "default-src"

  SERVER_HDR="$(printf '%s\n' "${HTTPS_HEADERS}" | tr -d '\r' | grep -i '^Server:' | head -n1 || true)"
  if [[ -z "${SERVER_HDR}" ]] || ! printf '%s\n' "${SERVER_HDR}" | grep -qE 'nginx/[0-9]'; then
    pass "Server 버전 정보 숨김 확인 (${SERVER_HDR:-헤더 없음})"
  else
    fail "Server 헤더에 Nginx 버전 노출됨: ${SERVER_HDR}"
  fi
fi

# 3) /metrics 외부 403 차단 확인
section "3. /metrics 외부 차단 (403)"
if require_cmd curl; then
  METRICS_CODE="$(curl -k -sS -o /dev/null -w '%{http_code}' --max-time 5 "${HTTPS_URL}/metrics" 2>/dev/null || echo "000")"
  if [[ "${METRICS_CODE}" == "403" ]]; then
    pass "/metrics 외부 요청 403 차단 확인"
  else
    fail "/metrics 외부 요청 차단 실패 (기대: 403, 실제: ${METRICS_CODE})"
  fi
fi

# 4) Rate Limit 유발 시 429 발생 확인
section "4. Rate Limit (429) 동작 확인"
if require_cmd curl; then
  RL_TMP="$(mktemp)"
  for _ in $(seq 1 "${RATE_LIMIT_REQUESTS}"); do
    curl -k -sS -o /dev/null -w '%{http_code}\n' --max-time 5 "${HTTPS_URL}/health" >>"${RL_TMP}" 2>/dev/null &
  done
  wait

  TOTAL_429="$(grep -c '^429$' "${RL_TMP}" || true)"
  SUMMARY="$(sort "${RL_TMP}" | uniq -c | awk '{printf "%s:%s ", $2, $1}')"
  rm -f "${RL_TMP}"

  echo "  응답 코드 분포(${RATE_LIMIT_REQUESTS}건 병렬): ${SUMMARY:-none}"
  if [[ "${TOTAL_429}" -gt 0 ]]; then
    pass "Rate Limit 초과 시 429 응답 확인 (429 건수: ${TOTAL_429})"
  else
    fail "Rate Limit 429 응답이 발생하지 않음 (동시 요청 수 RATE_LIMIT_REQUESTS=${RATE_LIMIT_REQUESTS})"
  fi
fi

# 5) docker port / docker inspect로 db(5432), api(8000) 외부 미노출 및 backend_net internal=true 확인
section "5. 포트 미노출 및 backend_net 격리 (docker)"
if require_cmd docker; then
  DB_CID="$(docker compose ps -q db 2>/dev/null || true)"
  API_CID="$(docker compose ps -q api 2>/dev/null || true)"
  NGINX_CID="$(docker compose ps -q nginx 2>/dev/null || true)"

  if [[ -z "${DB_CID}" || -z "${API_CID}" || -z "${NGINX_CID}" ]]; then
    fail "docker compose 서비스(nginx/api/db)가 모두 실행 중인지 확인하세요."
  else
    DB_PORTS="$(docker port "${DB_CID}" 2>/dev/null || true)"
    if [[ -z "${DB_PORTS}" ]]; then
      pass "db(5432) 호스트 외부 포트 미노출 확인"
    else
      fail "db 포트가 호스트에 노출됨: ${DB_PORTS}"
    fi

    API_PORTS="$(docker port "${API_CID}" 2>/dev/null || true)"
    if [[ -z "${API_PORTS}" ]]; then
      pass "api(8000) 호스트 외부 포트 미노출 확인"
    else
      fail "api 포트가 호스트에 노출됨: ${API_PORTS}"
    fi

    NGINX_PORTS="$(docker port "${NGINX_CID}" 2>/dev/null || true)"
    if printf '%s\n' "${NGINX_PORTS}" | grep -q '80/tcp' && printf '%s\n' "${NGINX_PORTS}" | grep -q '443/tcp'; then
      UNEXPECTED_NGINX="$(printf '%s\n' "${NGINX_PORTS}" | grep -vE '^(80|443)/tcp' || true)"
      if [[ -z "${UNEXPECTED_NGINX}" ]]; then
        pass "nginx가 80/443 포트만 외부 노출함"
      else
        warn "nginx에 80/443 외 추가 포트가 노출됨: ${UNEXPECTED_NGINX}"
      fi
    else
      fail "nginx 80/443 포트 바인딩 확인 실패: ${NGINX_PORTS:-none}"
    fi
  fi

  BACKEND_NET_NAME="$(docker network ls --format '{{.Name}}' | grep -E '(^|_)backend_net$' | head -n1 || true)"
  if [[ -z "${BACKEND_NET_NAME}" ]]; then
    fail "backend_net 네트워크를 찾을 수 없습니다."
  else
    IS_INTERNAL="$(docker network inspect "${BACKEND_NET_NAME}" --format '{{.Internal}}' 2>/dev/null || echo "false")"
    if [[ "${IS_INTERNAL}" == "true" ]]; then
      pass "${BACKEND_NET_NAME} internal=true 격리 확인"
    else
      fail "${BACKEND_NET_NAME} internal 설정이 true가 아님 (실제: ${IS_INTERNAL})"
    fi
  fi

  for svc in prometheus grafana alertmanager; do
    CID="$(docker compose ps -q "${svc}" 2>/dev/null || true)"
    if [[ -n "${CID}" ]]; then
      SVC_PORTS="$(docker port "${CID}" 2>/dev/null || true)"
      if [[ -n "${SVC_PORTS}" ]] && ! printf '%s\n' "${SVC_PORTS}" | grep -vq '127\.0\.0\.1:'; then
        pass "${svc} 로컬(127.0.0.1) 전용 바인딩 확인"
      elif [[ -n "${SVC_PORTS}" ]]; then
        warn "${svc} 바인딩이 127.0.0.1 외 인터페이스를 포함할 수 있음: ${SVC_PORTS}"
      fi
    fi
  done
fi

# 6) nginx 컨테이너에서 db 직접 연결 차단 확인
section "6. nginx -> db 직접 연결 차단"
if require_cmd docker; then
  NGINX_CID_SEC6="$(docker compose ps -q nginx 2>/dev/null || true)"
  if [[ -z "${NGINX_CID_SEC6}" ]]; then
    fail "nginx 컨테이너가 실행 중이지 않아 db:5432 직접 연결 차단을 검증할 수 없습니다."
  elif docker compose exec -T nginx sh -c 'nc -z -w 2 db 5432' >/dev/null 2>&1; then
    fail "nginx 컨테이너에서 db:5432 직접 연결이 성공함 (망분리 실패)"
  else
    pass "nginx 컨테이너에서 db:5432 직접 연결 차단 확인"
  fi
fi

# 7) .env 추적 제외 및 평문 시크릿 기본 점검
section "7. .env 추적 제외 및 평문 시크릿 기본 점검"
if [[ -f ".gitignore" ]] && grep -qE '^\s*\.env\s*$' ".gitignore"; then
  pass ".gitignore에 .env 제외 규칙 존재"
else
  fail ".gitignore에 .env 제외 규칙이 없음"
fi

if command -v git >/dev/null 2>&1 && git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  if [[ -n "$(git ls-files -- '.env' 'nginx/certs/*.key' 2>/dev/null || true)" ]]; then
    fail "Git 추적 대상에 .env 또는 개인키(*.key)가 포함됨"
  else
    pass "Git 추적 대상에서 .env 및 nginx/certs/*.key 제외됨"
  fi
else
  warn "현재 경로가 Git 저장소가 아니어서 git ls-files 검증은 건너뜁니다."
fi

if [[ -f "nginx/certs/server.key" ]]; then
  KEY_PERM="$(stat -c '%a' nginx/certs/server.key 2>/dev/null || echo "")"
  if [[ "${KEY_PERM}" == "600" || "${KEY_PERM}" == "400" ]]; then
    pass "개인키 권한 안전 확인 (nginx/certs/server.key: ${KEY_PERM})"
  else
    warn "개인키 권한 점검 필요 (현재: ${KEY_PERM:-unknown}, 권장: 600)"
  fi
else
  warn "nginx/certs/server.key가 아직 없습니다. bash nginx/generate-cert.sh 로 생성하세요."
fi

# compose/설정 파일 내 명백한 하드코딩 시크릿(변수 치환 ${...} 제외) 기본 스캔
SECRET_TARGETS=()
[[ -f "docker-compose.yml" ]] && SECRET_TARGETS+=("docker-compose.yml")
[[ -d "nginx" ]] && SECRET_TARGETS+=("nginx")
[[ -d "api" ]] && SECRET_TARGETS+=("api")
[[ -d "monitoring" ]] && SECRET_TARGETS+=("monitoring")

if [[ ${#SECRET_TARGETS[@]} -gt 0 ]]; then
  SECRET_HITS="$(
    grep -rnE '(POSTGRES_PASSWORD|APP_DB_PASSWORD|GF_SECURITY_ADMIN_PASSWORD|API_KEY|SECRET_KEY|AWS_SECRET_ACCESS_KEY)[[:space:]]*[:=][[:space:]]*["'\'']?[^${[:space:]"'\'']' \
      "${SECRET_TARGETS[@]}" \
      --exclude='*.crt' --exclude='*.key' --exclude='*.pem' 2>/dev/null \
      | grep -vE '(change_me|example|<|TODO|\$\{|os\.getenv|os\.environ)' || true
  )"
  if [[ -z "${SECRET_HITS}" ]]; then
    pass "설정/소스 내 명백한 평문 시크릿 패턴 미발견"
  else
    warn "평문 시크릿 의심 라인 확인 필요:"
    printf '%s\n' "${SECRET_HITS}"
  fi
fi

# 결과 요약
echo ""
echo "========================================"
echo "점검 결과: PASS=${PASS_COUNT}, FAIL=${FAIL_COUNT}, WARN=${WARN_COUNT}"
echo "========================================"

if [[ "${FAIL_COUNT}" -gt 0 ]]; then
  exit 1
fi
exit 0
