# 재해 복구(DR) 런북 및 관제·백업 운영 가이드

> 기준 환경: **Windows WSL2 Ubuntu + Docker Desktop**
> 관련 파일: `scripts/backup.sh`, `scripts/restore.sh`, `scripts/drill.sh`, `monitoring/`, `docs/RCA_TEMPLATE.md`

---

## 1. RTO / RPO 목표 및 측정법

| 구분 | 설명 | 실습 목표치 | 측정 방법 |
| --- | --- | --- | --- |
| **RTO** (목표 복구 시간) | 장애 인지·조치 시작부터 `/ready` 200 및 핵심 데이터 정상화까지 걸린 시간 | DB 재기동: **60초 이내**<br>백업 복구: **120초 이내** | `scripts/drill.sh`의 `end_ts - start_ts` 실측값(초) |
| **RPO** (목표 복구 시점) | 장애 시 감수 가능한 최대 데이터 손실 구간 | 자동 백업 주기 기준: **최대 24시간**<br>(일 1회 `cron` 기준)<br>사전 백업 훈련 시: **0건** | 마지막 성공 백업 시각과 장애 시점 차이 / 복구 후 기준 레코드 유무 |

> 실제로 측정하지 않은 수치는 보고서(`docs/RCA_TEMPLATE.md`)에 반드시 `미측정`으로 기재합니다.

---

## 2. 자동 백업(`cron`) 등록 예시

WSL2 Ubuntu에서 `crontab -e`를 열고 아래 예시를 추가합니다 (매일 새벽 03:00 자동 백업 + 로그 기록).

```cron
# 매일 03:00 PostgreSQL 자동 백업 (경로는 실제 클론 위치로 수정)
0 3 * * * cd /path/to/infra-lab && /usr/bin/bash scripts/backup.sh >> /var/log/infra-lab-backup.log 2>&1
```

사전 동작 확인:

```bash
cd /path/to/infra-lab
cp -n .env.example .env   # 실제 비밀번호로 교체
chmod +x scripts/backup.sh scripts/restore.sh scripts/drill.sh
bash scripts/backup.sh
ls -lh backups/
```

> WSL2는 세션/재부팅 시 `cron` 서비스가 꺼져 있을 수 있으므로 `sudo service cron status` / `sudo service cron start`를 확인하세요.

---

## 3. 3-2-1 백업 원칙 체크리스트

- [ ] **3개 사본 유지:** 운영 DB 볼륨(`pgdata`) + 로컬 백업(`BACKUP_DIR/*.sql.gz`) + 오프사이트 사본
- [ ] **2개 이상 저장 매체:** 로컬 SSD(WSL2/Docker 볼륨) + 외부 클라우드 객체 스토리지 또는 별도 NAS
- [ ] **1개 오프사이트 보관:** 물리적으로 분리된 저장소로 전송 (`rclone`, `aws s3 cp`, `rsync` 등 예시 참고 — `scripts/backup.sh` 상단 주석)
- [ ] **무결성 검증:** 백업마다 `.sha256` 체크섬 생성, 복구 전 `sha256sum -c` 자동 통과 확인
- [ ] **보관 주기 정리:** `.env`의 `BACKUP_RETENTION_DAYS`(기본 `7`) 초과 백업 및 체크섬 자동 삭제
- [ ] **정기 복구 테스트:** 최소 월 1회 `bash scripts/drill.sh data-recovery`로 실제 복구 가능 여부 검증

---

## 4. 관제 및 경보 운영 점검

| 컴포넌트 | 로컬 확인 주소 | 확인 포인트 |
| --- | --- | --- |
| Prometheus | `http://127.0.0.1:9090` | **Status → Targets**에서 `api`·`nginx`·`blackbox-http`(외부 운영 URL 6종) 타깃 `UP`, **Alerts**에서 규칙(12개) 로드 확인 |
| Grafana | `http://127.0.0.1:3000` | `Infra Lab - API & DB Overview` 대시보드(14개 패널) 자동 표시 여부 |
| Alertmanager | `http://127.0.0.1:9093` | 경보 수신·그룹핑 상태 및 `inhibit_rules` 동작 확인 |

### 설정 파일 문법 점검 명령어

```bash
docker compose exec -T prometheus promtool check config /etc/prometheus/prometheus.yml
docker compose exec -T prometheus promtool check rules /etc/prometheus/alert_rules.yml
docker compose exec -T alertmanager amtool check-config /etc/alertmanager/alertmanager.yml
```

> **외부 운영 URL 경보 범위 (`blackbox-http`):** `blackbox-exporter`가 로고스온·달란트 지갑 운영 URL 6곳을 30초 주기로 HTTPS GET 프로브하며, `ExternalUrlDown`, `BlackboxProbeTargetScrapeDown`, `ExternalUrlHighLatency`(2초 초과), `ExternalUrlSslCertExpiringSoon`(잔여 14일 미만) 규칙으로 감시합니다.

> **429 경보 범위 (보완 완료):** Nginx가 Rate Limit으로 차단한 `429`는 FastAPI(`api:8000`)까지 도달하지 않지만, `nginxlog-exporter` 사이드카가 읽기 전용 로그 볼륨(`nginx_logs`)에서 상태코드를 수집해 `NginxRateLimit429Surge` 경보 규칙과 Grafana 대시보드 패널로 감지합니다. `Api4xxOr429Surge`, `Api429RateLimitDetected`는 API까지 도달한 4xx/429를 감지합니다.

> **보안 주의 (웹훅 URL):** `monitoring/alertmanager/alertmanager.yml`은 실제 비밀 웹훅 URL을 하드코딩하지 않도록 기본 로컬 더미 주소를 사용합니다. Alertmanager v0.27은 YAML 내 환경변수 치환을 기본 지원하지 않으므로, 실서비스 연동 시 Git 제외 시크릿 파일(`url_file`) 또는 배포 시 `envsubst` 생성 방식을 사용하세요.

---

## 5. 장애 재현 훈련 3종 절차

전체 스택(`docker compose up -d --build`)이 정상 기동되고 `https://localhost/ready`가 `200`인 상태에서 실행합니다.

```mermaid
flowchart LR
    A["1) db-down\nDB 강제 종료 -> 재기동"] --> B["RTO 측정\n(/ready 503 -> 200)"]
    C["2) rate-limit\n동시 버스트 60건"] --> D["Nginx 429\n차단 확인"]
    E["3) data-recovery\n항목 생성 -> 백업 -> 삭제 -> 복구"] --> F["RTO/RPO 측정\n(데이터 0건 손실)"]
    B --> G["RCA 보고서 작성\n(docs/rca/YYYY-MM-DD-*.md)"]
    D --> G
    F --> G
```

### 훈련 1: DB 강제 종료 및 복구 (`db-down`)

```bash
bash scripts/drill.sh db-down
```

- 수행 내용: `docker compose stop db` → `/ready`가 `503`으로 전환됨을 확인 → `docker compose start db` → `/ready` `200` 복구 시점까지 RTO(초) 측정.
- 추가 확인: Prometheus `DatabaseDown` 경보가 30초 이상 지속 시 `firing`으로 전환되는지 확인.

### 훈련 2: Rate Limit 유발 (`rate-limit`)

```bash
bash scripts/drill.sh rate-limit
# 요청 수 조정 예시
RATE_LIMIT_REQUESTS=100 bash scripts/drill.sh rate-limit
```

- 수행 내용: `https://localhost/health`로 동시 버스트 요청 전송 후 `200`/`429`/기타 응답 건수 집계.
- 통과 기준: `429` 응답이 1건 이상 발생.

### 훈련 3: 데이터 삭제 후 복구 (`data-recovery`)

```bash
bash scripts/drill.sh data-recovery
```

- 수행 내용: 테스트 항목 생성(`POST /items`) → `scripts/backup.sh`로 백업 및 체크섬 생성 → `DELETE /items/{id}`로 삭제 확인 → `scripts/restore.sh <백업파일> --yes`로 복구 → RTO(초) 및 마커 항목 복구 여부(RPO) 확인.

### 수동 복구 절차 (`restore.sh`)

```bash
# 대화형 확인 후 복구
bash scripts/restore.sh backups/pg_infralab_YYYYMMDD_HHMMSS.sql.gz

# 자동화/훈련용 (확인 프롬프트 생략)
bash scripts/restore.sh backups/pg_infralab_YYYYMMDD_HHMMSS.sql.gz --yes
```

---

## 6. RCA 보고서 연계 절차

훈련 또는 실제 장애가 끝나면 `docs/RCA_TEMPLATE.md`를 복사해 실측 기록을 남깁니다.

```bash
mkdir -p docs/rca
cp docs/RCA_TEMPLATE.md docs/rca/$(date +%Y-%m-%d)-db-down-drill.md
```

기록 필수 항목:
1. 발생·인지·복구 시각(KST)과 **실측 RTO/RPO** (미실행 시 `미측정` 표기)
2. `drill.sh` 출력 로그와 Prometheus/Alertmanager 경보 상태 캡처(비밀번호·토큰 제거)
3. 근본 원인·기여 요인 분리 및 재발 방지 액션(P1/P2, 담당, 기한)
4. 이번 훈련에서 확인하지 못한 **미검증 항목** 명시
