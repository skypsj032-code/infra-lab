#!/usr/bin/env bash
set -euo pipefail

# PostgreSQL 자동 백업 스크립트 (3-2-1 원칙 기반)
# - .env에서 POSTGRES_DB, POSTGRES_USER, BACKUP_DIR, BACKUP_RETENTION_DAYS 로드
# - pg_dump 결과를 gzip 압축 + SHA256 체크섬 생성
# - 보관 주기 초과 백업(.sql.gz, .sha256) 자동 정리
#
# 사용법:
#   bash scripts/backup.sh
#
# 3-2-1 백업 원칙 적용 가이드 (오프사이트 복사 예시):
#   - 3개 사본: 운영 볼륨(pgdata) + 로컬 백업(BACKUP_DIR) + 오프사이트 사본
#   - 2개 매체: 로컬 SSD/WSL2 볼륨 + 외부 객체 스토리지 또는 별도 NAS
#   - 1개 오프사이트: 아래 명령 중 하나를 cron 후속 단계로 추가하세요.
#
#   [예시 1] rclone으로 Google Drive / S3 호환 스토리지 복사
#     rclone copy "${BACKUP_FILE}" remote:infra-lab-backups/
#     rclone copy "${CHECKSUM_FILE}" remote:infra-lab-backups/
#
#   [예시 2] AWS S3 / MinIO 복사
#     aws s3 cp "${BACKUP_FILE}" s3://my-bucket/infra-lab-backups/
#     aws s3 cp "${CHECKSUM_FILE}" s3://my-bucket/infra-lab-backups/
#
#   [예시 3] 별도 서버/NAS로 rsync 복사 (SSH 키 인증 권장)
#     rsync -az "${BACKUP_FILE}" "${CHECKSUM_FILE}" backup-user@nas.local:/backups/infra-lab/

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
ENV_FILE="${ENV_FILE:-${PROJECT_DIR}/.env}"

if [[ ! -f "${ENV_FILE}" ]]; then
  echo "[ERROR] .env 파일을 찾을 수 없습니다: ${ENV_FILE}" >&2
  echo "        먼저 'cp .env.example .env' 후 비밀번호를 설정하세요." >&2
  exit 1
fi

set -a
# shellcheck disable=SC1090
source "${ENV_FILE}"
set +a

: "${POSTGRES_DB:?POSTGRES_DB must be set in .env}"
: "${POSTGRES_USER:?POSTGRES_USER must be set in .env}"

BACKUP_DIR="${BACKUP_DIR:-${PROJECT_DIR}/backups}"
# 상대 경로인 경우 프로젝트 루트 기준으로 해석
if [[ "${BACKUP_DIR}" != /* ]]; then
  BACKUP_DIR="${PROJECT_DIR}/${BACKUP_DIR#./}"
fi
BACKUP_RETENTION_DAYS="${BACKUP_RETENTION_DAYS:-7}"

if ! [[ "${BACKUP_RETENTION_DAYS}" =~ ^[0-9]+$ ]]; then
  echo "[ERROR] BACKUP_RETENTION_DAYS는 0 이상의 정수여야 합니다: ${BACKUP_RETENTION_DAYS}" >&2
  exit 1
fi

mkdir -p "${BACKUP_DIR}"

TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
BACKUP_NAME="pg_${POSTGRES_DB}_${TIMESTAMP}.sql.gz"
BACKUP_FILE="${BACKUP_DIR}/${BACKUP_NAME}"
TMP_FILE="${BACKUP_FILE}.tmp"
CHECKSUM_FILE="${BACKUP_FILE}.sha256"

cleanup_tmp() {
  rm -f "${TMP_FILE}"
}
trap cleanup_tmp EXIT

echo "[INFO] 백업 시작: DB=${POSTGRES_DB}, USER=${POSTGRES_USER}, DEST=${BACKUP_FILE}"

# --clean --if-exists로 복구 시 기존 테이블 교체 가능, 권한(GRANT) 정보는 유지하여 app_user 권한 보존
(
  cd "${PROJECT_DIR}"
  docker compose exec -T db pg_dump \
    -U "${POSTGRES_USER}" \
    -d "${POSTGRES_DB}" \
    --clean \
    --if-exists
) | gzip -c > "${TMP_FILE}"

if [[ ! -s "${TMP_FILE}" ]]; then
  echo "[ERROR] 백업 파일이 비어 있습니다. DB 상태와 로그를 확인하세요." >&2
  exit 1
fi

mv "${TMP_FILE}" "${BACKUP_FILE}"

(
  cd "${BACKUP_DIR}"
  sha256sum "${BACKUP_NAME}" > "${BACKUP_NAME}.sha256"
)

FILE_SIZE="$(du -h "${BACKUP_FILE}" | awk '{print $1}')"
echo "[OK] 백업 완료: ${BACKUP_FILE} (${FILE_SIZE})"
echo "[OK] 체크섬 생성: ${CHECKSUM_FILE}"

# 보관 주기 초과 백업 정리
DELETED_COUNT=0
while IFS= read -r -d '' old_file; do
  rm -f "${old_file}" "${old_file}.sha256"
  DELETED_COUNT=$((DELETED_COUNT + 1))
done < <(find "${BACKUP_DIR}" -maxdepth 1 -type f -name "pg_${POSTGRES_DB}_*.sql.gz" -mtime "+${BACKUP_RETENTION_DAYS}" -print0)

echo "[INFO] 오래된 백업 정리 완료 (기준: ${BACKUP_RETENTION_DAYS}일 초과, 삭제: ${DELETED_COUNT}건)"
