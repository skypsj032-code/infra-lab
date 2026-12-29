# 인프라 랩 (4단계 온프레미스형 인프라 프로젝트)
[![Infra Lab CI](https://github.com/skypsj032-code/infra-lab/actions/workflows/ci.yml/badge.svg)](https://github.com/skypsj032-code/infra-lab/actions/workflows/ci.yml)

Windows WSL2 Ubuntu와 Docker Desktop(무료 오픈소스) 환경에서 3티어 망 분리, TLS·CI 보안, 실시간 관제·경보, 자동 백업·DR 훈련까지 한 번에 구축하고 검증하는 실습 프로젝트입니다.

## 1. 4단계 구성 요약

| 단계 | 구성 범위 | 핵심 산출물 | 검증 기준 |
| --- | --- | --- | --- |
| 1단계 | 망 분리 3티어 + L7 프록시 | `docker-compose.yml`, `api/`, `db/init.sh`, `db/init.sql` | `nginx`(80/443)만 외부 노출, `api`·`db` 포트 미노출, `backend_net` 내부 전용(`internal: true`), `app_user` 최소 권한 |
| 2단계 | 기초 보안 & CI | `nginx/nginx.conf`, `nginx/generate-cert.sh`, `scripts/verify-security.sh`, `.github/workflows/ci.yml` | 자체 서명 TLS, HTTP→HTTPS 301, Rate Limit(429), 보안 헤더, `/metrics` 403 차단, CI 문법·스모크·빌드 체크 |
| 3단계 | 실시간 관제 & 경보 | `monitoring/prometheus/`, `monitoring/alertmanager/`, `monitoring/grafana/`, `monitoring/blackbox-exporter/` | `api`·`nginx`·`blackbox-http`(운영 URL 6종) 타깃 `UP`, 14개 패널 대시보드 자동 로드, 가용성·에러율·지연·429·외부 URL 경보 규칙 |
| 4단계 | 자동 백업 & DR 훈련 | `scripts/backup.sh`, `scripts/restore.sh`, `scripts/drill.sh`, `docs/DR_RUNBOOK.md`, `docs/RCA_TEMPLATE.md` | `pg_dump`+gzip+SHA256 자동 정리(3-2-1 원칙), 장애 훈련 3종, 실측 RTO/RPO, RCA 보고서 |

설계 계약 상세(네트워크, 포트, 환경변수, API 엔드포인트)는 [ARCHITECTURE.md](ARCHITECTURE.md)에 정리되어 있습니다.

## 2. 전체 아키텍처 다이어그램

```mermaid
flowchart LR
    Client["외부 클라이언트 (curl / 브라우저)"] -->|80/443만 개방| Nginx["nginx (L7 프록시 + TLS + Rate Limit)"]
    subgraph frontend_net["frontend_net (bridge)"]
        Nginx -->|proxy_pass http://api:8000| API["api (FastAPI)"]
    end
    subgraph backend_net["backend_net (internal: true)"]
        API -->|app_user 최소 권한| DB[("db (PostgreSQL 16)")]
    end
    subgraph monitoring_net["monitoring_net (bridge)"]
        LogExp["nginxlog-exporter (:4040 내부)"] -->|scrape| Prom["prometheus (:9090 localhost)"]
        BBExp["blackbox-exporter (:9115 내부)"] -->|probe scrape| Prom
        Prom -->|scrape api:8000/metrics| API
        Prom --> Alert["alertmanager (:9093 localhost)"]
        Graf["grafana (:3000 localhost)"] --> Prom
    end
    BBExp -.->|HTTPS GET 헬스체크| ExtURLs["외부 운영 URL (로고스온 · 달란트 지갑)"]
    Nginx -.->|읽기 전용 로그 볼륨 nginx_logs| LogExp
    Alert -->|webhook| Hook["웹훅 수신 엔드포인트 (예시)"]
```

## 3. 폴더 구조 (28개 파일)

```text
infra-lab/
├── README.md                                  # 통합 실행·검증 가이드
├── ARCHITECTURE.md                            # 설계·팀 공통 계약
├── .env.example                               # 환경변수 템플릿
├── .gitignore                                 # 시크릿·인증서 키·백업 추적 제외
├── docker-compose.yml                         # 3티어 + 관제 통합 스택
├── api/
│   ├── Dockerfile                             # Python 3.12-slim, non-root 실행
│   ├── requirements.txt                       # FastAPI, uvicorn, psycopg, prometheus-client
│   └── main.py                                # /health, /ready, /items, /metrics
├── db/
│   ├── init.sh                                # 환경변수 주입 래퍼(서브쉘 격리)
│   └── init.sql                               # app_user 최소 권한 + items 테이블
├── .github/workflows/
│   └── ci.yml                                 # Python·쉘 문법, 스모크, Compose, Docker 빌드
├── nginx/
│   ├── nginx.conf                             # TLS 1.2/1.3, Rate Limit, 보안 헤더, /metrics 차단
│   └── generate-cert.sh                       # 자체 서명 인증서 생성 (SAN: localhost, 127.0.0.1)
├── scripts/
│   ├── verify-security.sh                     # 보안·망분리·시크릿 7종 자동 점검
│   ├── backup.sh                              # pg_dump + gzip + SHA256 + 보관 주기 정리
│   ├── restore.sh                             # 체크섬 검증 후 복구 + 건수 확인
│   └── drill.sh                               # 장애 훈련 3종 (db-down, rate-limit, data-recovery)
├── monitoring/
│   ├── nginxlog-exporter/
│   │   └── config.yml                         # Nginx access.log 상태코드(429 포함) 수집 설정
│   ├── blackbox-exporter/
│   │   └── blackbox.yml                       # 외부 운영 URL HTTP/HTTPS 프로브 설정
│   ├── prometheus/
│   │   ├── prometheus.yml                     # api/nginx/blackbox-http 스크랩 및 경보 연동
│   │   └── alert_rules.yml                    # API/DB 다운, 5xx, 지연, 4xx/429, 외부 URL 경보 규칙
│   ├── alertmanager/
│   │   └── alertmanager.yml                   # 웹훅 기본 수신 및 파생 경보 억제 규칙
│   └── grafana/provisioning/
│       ├── datasources/
│       │   └── prometheus.yml                 # http://prometheus:9090 기본 데이터소스
│       └── dashboards/
│           ├── dashboard.yml                  # 대시보드 파일 프로비저닝
│           └── infra-lab-overview.json        # API·DB·Nginx·운영 URL 관제 대시보드(14개 패널)
└── docs/
    ├── DR_RUNBOOK.md                          # cron·3-2-1·장애 훈련·RCA 연계 런북
    ├── RCA_TEMPLATE.md                        # 근본 원인 분석 보고서 양식
    └── rca/
        └── 2026-12-29-dr-drills.md            # 장애 재현 훈련 3종 실측 RCA 보고서
```

## 4. 사전 준비 (Windows WSL2 Ubuntu + Docker Desktop)

### 권장 방법: Docker Desktop + WSL Integration
1. Windows에 [Docker Desktop](https://www.docker.com/products/docker-desktop/)을 설치하고 실행합니다.
2. **Settings -> Resources -> WSL Integration**에서 `Ubuntu`를 활성화합니다.
3. WSL2 Ubuntu 터미널에서 아래 명령으로 동작을 확인합니다.

```bash
docker --version
docker compose version
openssl version
curl --version
python3 --version
```

### 대안: WSL2 Ubuntu 내 `docker.io` 직접 사용 시
Docker Desktop 대신 WSL2 Ubuntu 내부의 `docker.io` 데몬을 직접 사용할 때 `docker compose` 플러그인이 없거나 `/var/run/docker.sock` 권한 거부(`permission denied`)가 발생하면 먼저 아래 사전 조치를 실행하세요.

```bash
sudo apt-get update && sudo apt-get install -y docker-compose-v2 openssl curl python3
sudo usermod -aG docker "$USER"
# 그룹 권한 적용을 위해 WSL 터미널을 닫고 다시 열거나 아래 명령 실행
newgrp docker
```

## 5. 빠른 시작 (1회 초기 실행)

WSL2 Ubuntu 터미널에서 아래 명령어를 순서대로 복사해 실행하세요.

```bash
# 1. 저장소 클론 및 프로젝트 폴더로 이동
git clone https://github.com/skypsj032-code/infra-lab.git
cd infra-lab

# 2. .env 생성 (생성 후 change_me_* 비밀번호 3종을 반드시 교체)
cp -n .env.example .env
nano .env

# 3. 쉘 스크립트 실행 권한 부여
chmod +x db/init.sh nginx/generate-cert.sh scripts/*.sh

# 4. 자체 서명 TLS 인증서 생성 (SAN: DNS:localhost, IP:127.0.0.1)
bash nginx/generate-cert.sh

# 5. Compose 문법 검증 및 전체 스택 빌드·기동
docker compose config -q
docker compose up -d --build
docker compose ps
```

> `.env`의 `POSTGRES_PASSWORD`, `APP_DB_PASSWORD`, `GF_SECURITY_ADMIN_PASSWORD`를 강력한 값으로 교체한 뒤 기동하세요. `.env`와 `nginx/certs/*.key`는 `.gitignore`로 Git 추적에서 제외됩니다.

## 6. 단계별 통합 검증 명령어

### 1단계: 망 분리 3티어 및 DB 최소 권한

```bash
# 컨테이너 상태 및 헬스체크
docker compose ps

# API 생존·준비 상태 및 CRUD 동작 확인 (자체 서명 인증서라 -k 사용)
curl -k -sS https://localhost/health
curl -k -sS https://localhost/ready
ITEM_ID=$(curl -k -sS -X POST https://localhost/items \
  -H "Content-Type: application/json" \
  -d '{"name":"smoke-test"}' | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])')
curl -k -sS https://localhost/items
curl -k -sS -X DELETE "https://localhost/items/${ITEM_ID}"

# DB 계정·테이블 권한 확인 (.env 변수 로드)
set -a && source .env && set +a
docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "\du" -c "\dp public.items"

# 최소 권한 음성 테스트: app_user의 DDL(CREATE TABLE) 차단 확인 (permission denied가 정상)
docker compose exec -T db env PGPASSWORD="$APP_DB_PASSWORD" \
  psql -U "$APP_DB_USER" -d "$POSTGRES_DB" -c "CREATE TABLE should_fail (id int);"
```

### 2단계: TLS·보안 헤더·Rate Limit·CI

```bash
# Nginx 설정 문법 검사
docker compose exec -T nginx nginx -t

# 보안·TLS·망분리·시크릿 자동 점검 (7종)
bash scripts/verify-security.sh

# 로컬 CI 정적 점검 (GitHub Actions ci.yml과 동일 범위)
python3 -m py_compile api/main.py
sh -n db/init.sh
bash -n nginx/generate-cert.sh scripts/verify-security.sh scripts/backup.sh scripts/restore.sh scripts/drill.sh
docker compose config -q
```

### 3단계: 실시간 관제 및 경보

로컬 전용(`127.0.0.1`)으로 바인딩된 관제 화면:

| 컴포넌트 | 접속 주소 | 확인 항목 |
| --- | --- | --- |
| Prometheus | `http://127.0.0.1:9090` | **Status -> Targets**에서 `api`·`nginx`·`blackbox-http`(운영 URL 6종) 타깃 `UP`, **Alerts**에서 규칙 12개 로드 |
| Grafana | `http://127.0.0.1:3000` | `.env`의 관리자 계정 로그인 후 `Infra Lab - API & DB Overview` 대시보드 14개 패널 |
| Alertmanager | `http://127.0.0.1:9093` | 경보 수신·그룹핑 및 `ApiDown` 억제 규칙(`inhibit_rules`) |

```bash
# 설정·경보 규칙 문법 검증
docker compose exec -T prometheus promtool check config /etc/prometheus/prometheus.yml
docker compose exec -T prometheus promtool check rules /etc/prometheus/alert_rules.yml
docker compose exec -T alertmanager amtool check-config /etc/alertmanager/alertmanager.yml
```

주의사항:
- **외부 운영 URL 헬스체크(`blackbox-exporter`):** 내부 `monitoring_net` 전용 사이드카(외부 포트 미노출)로 로고스온 3종(`검색순위 API`, `PWA 웹앱`, `업데이트 JSON`)과 달란트 지갑 3종(`메인`, `D1 API`, `랜딩 Pages`)의 HTTP 200·응답시간·TLS 만료 잔여일수를 30초 간격으로 수집합니다. `logoson-services` Worker는 미배포(404) 상태라 제외했습니다.
- **Nginx 단 429 메트릭 보완 완료:** 오픈소스 `nginx-prometheus-exporter`는 `stub_status`만 노출해 상태코드(`429`) 집계가 불가능합니다. 대신 `prometheus-nginxlog-exporter` 사이드카를 `monitoring_net`에 두고 `nginx_logs` 읽기 전용 공유 볼륨으로 `access.log`를 파싱해 `NginxRateLimit429Surge` 경보와 Grafana 패널을 연동했습니다.
- **Alertmanager 웹훅 시크릿:** Alertmanager v0.27은 설정 YAML 안의 `${ALERT_WEBHOOK_URL}` 환경변수 치환을 기본 지원하지 않습니다. 기본값은 로컬 더미 주소(`http://127.0.0.1:18080/webhook`)이며, 실제 Slack/Discord/HTTP 웹훅 연동 시에는 `.gitignore` 대상인 `docker-compose.override.yml`과 읽기 전용 시크릿 파일 마운트를 사용해 `docker-compose.yml`과 `monitoring/alertmanager/alertmanager.yml`의 CI 이식성을 유지하세요(`discord_configs`는 `webhook_url_file` 미지원으로 런타임 임시 설정 생성 방식 권장).

### 4단계: 자동 백업·복구·장애 훈련 3종·RCA

```bash
# 수동 백업 실행 및 결과 확인
bash scripts/backup.sh
ls -lh backups/

# 장애 훈련 3종
bash scripts/drill.sh db-down         # DB 강제 종료 -> /ready 503 -> 재기동 RTO(초) 측정
bash scripts/drill.sh rate-limit      # 동시 버스트 60건 -> 429 응답 확인
bash scripts/drill.sh data-recovery   # 항목 생성 -> 백업 -> 삭제 -> 복구 RTO/RPO 측정

# 수동 복구 (대화형 확인 / --yes 생략 가능)
bash scripts/restore.sh backups/pg_infralab_YYYYMMDD_HHMMSS.sql.gz
```

`cron` 자동 백업 등록, 3-2-1 백업 체크리스트, 오프사이트 전송 예시는 [docs/DR_RUNBOOK.md](docs/DR_RUNBOOK.md)를 참고하고, 훈련 또는 장애 완료 후 실측값은 [docs/RCA_TEMPLATE.md](docs/RCA_TEMPLATE.md)를 `docs/rca/YYYY-MM-DD-<주제>.md`로 복사해 기록하세요.

## 7. 현재 검증 현황 vs 미검증 항목

| 구분 | 항목 | 상태 | 비고 |
| --- | --- | --- | --- |
| 정적 검증 | 전체 28개 파일 LF 줄바꿈 확인 | 완료 | CRLF 0건 |
| 정적 검증 | YAML 7개 + Grafana 대시보드 JSON 파싱 | 완료 | Compose, CI, Prometheus, Alertmanager, Grafana |
| 정적 검증 | `python3 -m py_compile api/main.py` | 완료 | 문법 통과 |
| 정적 검증 | `sh -n db/init.sh` 및 `bash -n` 5개 스크립트 | 완료 | WSL2 Ubuntu 문법 통과 |
| 정적 검증 | 평문 시크릿 패턴 스캔 및 제외 파일 확인 | 완료 | 28개 추적 대상 파일 시크릿 패턴 0건 |
| 런타임 | `docker compose config -q`, 빌드, 8개 컨테이너 기동 | 완료 | `db`/`api` `healthy`, 전체 8개 `Up` |
| 런타임 | PostgreSQL 16 초기화 및 `app_user` 최소 권한 음성 테스트 | 완료 | `CREATE TABLE`/`DROP TABLE` 거부 확인 |
| 런타임 | `nginx -t`, 인증서 생성, `verify-security.sh` 7종 | 완료 | `PASS=20, FAIL=0, WARN=2` (비 Git 경로, `/mnt/c` drvfs 개인키 `777` 경고) |
| 런타임 | `promtool`, `amtool`, Prometheus 타겟 9개 `up`, Grafana 14개 패널 | 완료 | 외부 운영 URL 6종 및 Nginx `429` 메트릭 수집 확인 |
| 런타임 | `backup.sh`, `restore.sh`, `drill.sh` 3종 실측 RTO/RPO 및 첫 RCA | 완료 | `db-down` 2초, `rate-limit` 429 39건, `data-recovery` 1초·손실 0건 ([2026-12-29-dr-drills.md](docs/rca/2026-12-29-dr-drills.md)) |
| 외부 연동 | Alertmanager 실제 외부 웹훅(Discord/Slack/HTTP) 발송 테스트 | 생략 (기본값 유지) | 로컬 더미 주소(`http://127.0.0.1:18080/webhook`) 유지 |
| 원격 | GitHub Actions CI 워크플로 (문법·스모크·Compose·Docker 빌드) | 자동 검증 | `main` 브랜치 푸시·PR 시 실행 (상단 CI 배지 참고) |

## 8. 트러블슈팅 및 종료/정리

- **`docker: unknown command: docker compose`:** Docker Desktop WSL Integration을 켜거나 WSL2에서 `sudo apt-get install -y docker-compose-v2`를 실행하세요.
- **`permission denied while trying to connect to the docker API`:** `sudo usermod -aG docker "$USER"` 실행 후 WSL 터미널을 다시 여세요.
- **80 또는 443 포트 충돌:** Windows IIS, 기존 Nginx/Apache 등이 포트를 점유하는지 `sudo ss -tlnp | grep -E ':80|:443'`로 확인하고 중지하거나 `docker-compose.yml` 포트 매핑을 조정하세요.
- **자체 서명 인증서 경고:** 브라우저 보안 경고는 개발용 자체 서명 인증서 특성상 정상이며, `curl`에서는 `-k` 옵션을 사용합니다.
- **`db/init.sh` 변경이 반영되지 않을 때:** PostgreSQL 공식 이미지 초기화 스크립트는 `pgdata` 볼륨이 비어 있는 **최초 1회 기동 시**에만 실행됩니다. 초기화 테스트가 필요하면 데이터 백업 여부를 확인한 뒤 볼륨을 재생성하세요.

```bash
# 컨테이너 중지 및 제거 (pgdata·promdata·grafanadata 볼륨 보존)
docker compose down

# 주의: DB·관제 영속 데이터까지 모두 삭제하여 완전 초기화
docker compose down -v
```
