# 인프라 랩 아키텍처 및 팀 공통 계약 (Architecture & Contract)

4단계 온프레미스형 인프라 프로젝트를 **Windows WSL2 Ubuntu + Docker Desktop** 환경에서 구축·검증하기 위한 공통 설계 문서입니다. 모든 팀원은 아래 네트워크·서비스·환경변수·경로 계약을 기준으로 작업합니다.

## 1. 전체 아키텍처 다이어그램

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

## 2. 4단계 구성 및 마일스톤

| 단계 | 범위 | 핵심 검증 기준 |
| --- | --- | --- |
| 1단계 | 망 분리 3티어 + L7 프록시 | `nginx`(80/443)만 외부 노출, `api`·`db` 외부 포트 없음, `frontend_net`·`backend_net` 분리, `app_user` 최소 권한 |
| 2단계 | 기초 보안 & CI | 자체 서명 TLS, HTTP→HTTPS 301, Rate Limit(429), 보안 헤더, GitHub Actions CI 통과 |
| 3단계 | 실시간 관제 & 경보 | Prometheus 스크랩(`up=1`), Grafana 대시보드 연동, Alertmanager 경보 규칙 로드 |
| 4단계 | 자동 백업 & DR 훈련 | `pg_dump` 자동 백업/복구(3-2-1 원칙), 장애 훈련 3종, RTO 측정 및 RCA 보고서 작성 |

## 3. 네트워크 및 포트 계약

| 서비스명 (DNS) | 소속 네트워크 | 컨테이너 내부 포트 | 호스트 노출 포트 | 비고 |
| --- | --- | --- | --- | --- |
| `nginx` | `frontend_net` | `80`, `443` | `80:80`, `443:443` | 유일한 외부 진입점, `/metrics`는 외부 403 차단 |
| `nginxlog-exporter` | `monitoring_net` | `4040` | 미노출 | `nginx_logs` 읽기 전용 마운트, 429 등 L7 상태코드 메트릭 노출 |
| `blackbox-exporter` | `monitoring_net` | `9115` | 미노출 | 외부 운영 URL(로고스온·달란트 지갑 6종) HTTPS GET 헬스체크 |
| `api` | `frontend_net`, `backend_net`, `monitoring_net` | `8000` | 미노출 | DB는 `APP_DB_USER`로만 접속 |
| `db` | `backend_net` (`internal: true`) | `5432` | 미노출 | PostgreSQL 16, 영속 볼륨 `pgdata` 사용 |
| `prometheus` | `monitoring_net` | `9090` | `127.0.0.1:9090:9090` | 로컬 확인 전용 바인딩 |
| `grafana` | `monitoring_net` | `3000` | `127.0.0.1:3000:3000` | 로컬 확인 전용 바인딩 |
| `alertmanager` | `monitoring_net` | `9093` | `127.0.0.1:9093:9093` | 로컬 확인 전용 바인딩 |

## 4. 환경변수 계약 (`.env`)

실제 비밀값은 `.env`(Git 추적 제외)에만 넣고, 팀 공유는 `.env.example`을 기준으로 합니다.

- `POSTGRES_DB` (기본값 예시: `infralab`)
- `POSTGRES_USER` (관리자/백업 전용: `lab_admin`)
- `POSTGRES_PASSWORD` (강력한 비밀번호로 교체)
- `APP_DB_USER` (최소 권한 앱 계정: `app_user`)
- `APP_DB_PASSWORD` (강력한 비밀번호로 교체)
- `GF_SECURITY_ADMIN_USER` (예시: `admin`)
- `GF_SECURITY_ADMIN_PASSWORD` (강력한 비밀번호로 교체)
- `ALERT_WEBHOOK_URL` (선택, 기본은 로컬/더미 수신 URL)
- `BACKUP_DIR` (기본값 예시: `./backups`)
- `BACKUP_RETENTION_DAYS` (기본값 예시: `7`)

## 5. FastAPI 엔드포인트 계약

- `GET /health` — 프로세스 생존 확인 (200 JSON)
- `GET /ready` — DB 연결 확인 (`SELECT 1`, 실패 시 503)
- `GET /items` — 저장된 항목 목록 조회
- `POST /items` — 항목 생성 (`{"name": "..."}`)
- `DELETE /items/{id}` — 항목 삭제 (DR 데이터 삭제/복구 훈련용)
- `GET /metrics` — Prometheus 포맷 메트릭 노출 (Nginx 외부 경로에서는 차단)

## 6. 폴더 구조 및 담당 역할

```text
infra-lab/
├── README.md                                  # 인프라 팀장 (통합 실행·검증 가이드)
├── ARCHITECTURE.md                            # 인프라 팀장 (설계·공통 계약)
├── .env.example                               # 인프라 팀장 (환경변수 템플릿)
├── .gitignore                                 # 인프라 팀장 (시크릿·백업 추적 제외)
├── docker-compose.yml                         # 인프라 엔지니어 (3티어+관제 통합 스택)
├── api/                                       # 인프라 엔지니어
│   ├── Dockerfile                             # Python 3.12 non-root 이미지
│   ├── requirements.txt                       # FastAPI·psycopg·prometheus-client
│   └── main.py                                # /health, /ready, /items, /metrics
├── db/                                        # 인프라 엔지니어
│   ├── init.sh                                # 환경변수 주입 래퍼(서브쉘 격리)
│   └── init.sql                               # app_user 최소 권한 + items 테이블
├── .github/workflows/
│   └── ci.yml                                 # 인프라 엔지니어 (문법·스모크·Compose·빌드)
├── nginx/                                     # 보안 엔지니어
│   ├── nginx.conf                             # TLS·Rate Limit·보안 헤더·/metrics 차단
│   └── generate-cert.sh                       # 자체 서명 TLS 인증서 생성(SAN 포함)
├── scripts/
│   ├── verify-security.sh                     # 보안 엔지니어 (보안·망분리 7종 점검)
│   ├── backup.sh                              # SRE 엔지니어 (pg_dump+gzip+SHA256+정리)
│   ├── restore.sh                             # SRE 엔지니어 (체크섬 검증·복구)
│   └── drill.sh                               # SRE 엔지니어 (장애 훈련 3종·RTO/RPO)
├── monitoring/                                # SRE 엔지니어
│   ├── nginxlog-exporter/
│   │   └── config.yml                         # Nginx 상태코드(429 포함) 로그 메트릭 설정
│   ├── blackbox-exporter/
│   │   └── blackbox.yml                       # 외부 운영 URL HTTP/HTTPS 프로브 설정
│   ├── prometheus/
│   │   ├── prometheus.yml                     # api/nginx/blackbox-http 스크랩 및 경보 연동
│   │   └── alert_rules.yml                    # 가용성·5xx·지연·429·외부 URL 경보 규칙
│   ├── alertmanager/
│   │   └── alertmanager.yml                   # 웹훅 수신 및 억제 규칙
│   └── grafana/provisioning/
│       ├── datasources/
│       │   └── prometheus.yml                 # Prometheus 기본 데이터소스
│       └── dashboards/
│           ├── dashboard.yml                  # 대시보드 프로비저닝 설정
│           └── infra-lab-overview.json        # API·DB·Nginx·운영 URL 대시보드(14개 패널)
└── docs/
    ├── DR_RUNBOOK.md                          # SRE 엔지니어 (백업·3-2-1·훈련 런북)
    ├── RCA_TEMPLATE.md                        # 인프라 팀장 (근본 원인 분석 양식)
    └── rca/
        └── 2026-12-29-dr-drills.md            # 인프라 팀장 (장애 훈련 3종 실측 RCA)
```
