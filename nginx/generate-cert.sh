#!/usr/bin/env bash
set -euo pipefail

# 자체 서명 TLS 인증서 생성 스크립트 (WSL2/Ubuntu)
# 생성 경로: nginx/certs/server.crt, nginx/certs/server.key
# 사용법:
#   bash nginx/generate-cert.sh           # 기존 파일이 있으면 덮어쓰지 않음
#   bash nginx/generate-cert.sh --force   # 기존 파일이 있어도 재생성

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CERT_DIR="${SCRIPT_DIR}/certs"
CERT_FILE="${CERT_DIR}/server.crt"
KEY_FILE="${CERT_DIR}/server.key"
DAYS=365
FORCE=0

usage() {
  cat <<'EOF'
Usage: generate-cert.sh [--force] [--days N]

Options:
  --force     기존 인증서/개인키가 있어도 덮어씁니다.
  --days N    인증서 유효기간(일, 기본값: 365)
  -h, --help  도움말을 표시합니다.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --force)
      FORCE=1
      shift
      ;;
    --days)
      if [[ $# -lt 2 || ! "$2" =~ ^[0-9]+$ || "$2" -le 0 ]]; then
        echo "[ERROR] --days 뒤에 양의 정수를 지정해 주세요." >&2
        exit 1
      fi
      DAYS="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "[ERROR] 알 수 없는 옵션: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if ! command -v openssl >/dev/null 2>&1; then
  echo "[ERROR] openssl 명령을 찾을 수 없습니다. (sudo apt install openssl)" >&2
  exit 1
fi

mkdir -p "${CERT_DIR}"

if [[ ( -f "${CERT_FILE}" || -f "${KEY_FILE}" ) && "${FORCE}" -ne 1 ]]; then
  echo "[SKIP] 기존 인증서 파일이 이미 존재합니다:"
  [[ -f "${CERT_FILE}" ]] && echo "  - ${CERT_FILE}"
  [[ -f "${KEY_FILE}" ]] && echo "  - ${KEY_FILE}"
  echo "덮어쓰려면 --force 옵션을 붙여 실행하세요."
  exit 0
fi

TMP_CONF="$(mktemp)"
cleanup() {
  rm -f "${TMP_CONF}"
}
trap cleanup EXIT

cat > "${TMP_CONF}" <<'EOF'
[req]
default_bits       = 2048
prompt             = no
default_md         = sha256
x509_extensions    = v3_req
distinguished_name = dn

[dn]
C  = KR
ST = Seoul
L  = Seoul
O  = Infra Lab
OU = Security
CN = localhost

[v3_req]
basicConstraints = critical,CA:FALSE
keyUsage         = critical,digitalSignature,keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName   = @alt_names

[alt_names]
DNS.1 = localhost
IP.1  = 127.0.0.1
EOF

openssl req -x509 -nodes \
  -days "${DAYS}" \
  -newkey rsa:2048 \
  -keyout "${KEY_FILE}" \
  -out "${CERT_FILE}" \
  -config "${TMP_CONF}"

chmod 600 "${KEY_FILE}"
chmod 644 "${CERT_FILE}"

echo "[OK] 자체 서명 TLS 인증서 생성 완료"
echo "  - cert: ${CERT_FILE} (644)"
echo "  - key : ${KEY_FILE} (600)"
openssl x509 -in "${CERT_FILE}" -noout -subject -dates -ext subjectAltName
