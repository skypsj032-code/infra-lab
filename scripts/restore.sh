#!/usr/bin/env bash
set -euo pipefail

# PostgreSQL 백업 복구 스크립트
# - 지정된 .sql.gz 백업 파일의 SHA256 체크섬 검증 후 복구
# - 복구 전 사용자 확인 프롬프트 (--yes 로 생략 가능)
# - 복구 후 public.items 테이블 건수 확인
#
# 사용법:
#   bash scripts/restore.sh backups/pg_infralab_20261228_120000.sql.gz
#   bash scripts/restore.sh backups/pg_infralab_20261228_120000.sql.gz --yes

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
ENV_FILE="${ENV_FILE:-${PROJECT_DIR}/.env}"

AUTO_YES=0
BACKUP_INPUT=""

usage() {
  cat <<'EOF'
사용법: bash scripts/restore.sh <백업파일.sql.gz> [--yes]

옵션:
  --yes    복구 전 확인 프롬프트를 건너뜁니다.
  -h, --help  도움말을 출력합니다.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --yes|-y)
      AUTO_YES=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      echo "[ERROR] 알 수 없는 옵션: $1" >&2
      usage >&2
      exit 1
      ;;
    *)
      if [[ -n "${BACKUP_INPUT}" ]]; then
        echo "[ERROR] 백업 파일은 하나만 지정할 수 있습니다." >&2
        exit 1
      fi
      BACKUP_INPUT="$1"
      shift
      ;;
  esac
done

if [[ -z "${BACKUP_INPUT}" ]]; then
  echo "[ERROR] 복구할 백업 파일을 지정하세요." >&2
  usage >&2
  exit 1
fi

if [[ ! -f "${ENV_FILE}" ]]; then
  echo "[ERROR] .env 파일을 찾을 수 없습니다: ${ENV_FILE}" >&2
  exit 1
fi

set -a
# shellcheck disable=SC1090
source "${ENV_FILE}"
set +a

: "${POSTGRES_DB:?POSTGRES_DB must be set in .env}"
: "${POSTGRES_USER:?POSTGRES_USER must be set in .env}"

# 상대 경로인 경우 현재 작업 디렉터리 우선, 없으면 프로젝트 루트 기준으로 확인
if [[ -f "${BACKUP_INPUT}" ]]; then
  BACKUP_FILE="$(cd "$(dirname "${BACKUP_INPUT}")" && pwd)/$(basename "${BACKUP_INPUT}")"
elif [[ -f "${PROJECT_DIR}/${BACKUP_INPUT}" ]]; then
  BACKUP_FILE="$(cd "$(dirname "${PROJECT_DIR}/${BACKUP_INPUT}")" && pwd)/$(basename "${PROJECT_DIR}/${BACKUP_INPUT}")"
else
  echo "[ERROR] 백업 파일을 찾을 수 없습니다: ${BACKUP_INPUT}" >&2
  exit 1
fi

BACKUP_DIR="$(dirname "${BACKUP_FILE}")"
BACKUP_NAME="$(basename "${BACKUP_FILE}")"
CHECKSUM_FILE="${BACKUP_FILE}.sha256"

if [[ ! -f "${CHECKSUM_FILE}" ]]; then
  echo "[ERROR] 체크섬 파일을 찾을 수 없습니다: ${CHECKSUM_FILE}" >&2
  exit 1
fi

echo "[INFO] 체크섬 검증 중: ${CHECKSUM_FILE}"
(
  cd "${BACKUP_DIR}"
  sha256sum -c "${BACKUP_NAME}.sha256"
)
echo "[OK] 체크섬 검증 통과"

if [[ "${AUTO_YES}" -ne 1 ]]; then
  echo "[WARN] '${POSTGRES_DB}' 데이터베이스의 기존 데이터를 '${BACKUP_NAME}' 시점으로 덮어씁니다."
  read -r -p "계속하시겠습니까? (yes/no): " confirm
  if [[ "${confirm}" != "yes" ]]; then
    echo "[INFO] 복구를 취소했습니다."
    exit 0
  fi
fi

echo "[INFO] 복구 시작: ${BACKUP_FILE} -> DB=${POSTGRES_DB}"
(
  cd "${PROJECT_DIR}"
  gzip -dc "${BACKUP_FILE}" | docker compose exec -T db psql \
    -v ON_ERROR_STOP=1 \
    -U "${POSTGRES_USER}" \
    -d "${POSTGRES_DB}" \
    > /dev/null
)

ITEM_COUNT="$(
  cd "${PROJECT_DIR}"
  docker compose exec -T db psql \
    -t -A \
    -U "${POSTGRES_USER}" \
    -d "${POSTGRES_DB}" \
    -c "SELECT count(*) FROM public.items;"
)"

echo "[OK] 복구 완료: public.items 건수 = ${ITEM_COUNT}"
