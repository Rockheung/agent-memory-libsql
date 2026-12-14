# MemoryStack

cliproxy 앞에 기억 계층을 끼우는 도커 세트. **게이트웨이는 무상태다** —
모든 상태가 sqld(자체 호스팅 libSQL) + S3 호환 오브젝트 스토리지에 있다.

구성이 둘이다. 아래는 운영용이고, LLM 프록시 계층 없이 저장소만 필요하면
[포터블 구성](#포터블-구성-sqld--core)으로 간다.

```
클라이언트 (BrowserOS / LibreChat / 임의 OpenAI 호환)
      │  base URL 만 바꾸면 됨
      ▼
edge (nginx :EDGE_PORT)   ← team/agent/task 헤더 주입, /v1/models 우회
      ▼
memory-proxy (:8096)      ← 세션 초기화 · 컨텍스트 주입 · 대화 기록
      ├─────────────────► cliproxy (외부)    모델 라우팅 · effort · web_search
      └─────────────────► core (:8420)       L0~L3 · Skill
                              ├─► sqld        메타 · L0/L1 · 벡터 · Skill
                              └─► S3 호환     L2/L3 md · JSONL · checkpoint · 첨부
```

## 왜 엣지가 필요한가

1. **헤더 주입** — BrowserOS 등 클라이언트 프로바이더 설정에는 커스텀 헤더 필드가
   없다. MemoryProxy 의 `headerAutoSelect` 가 요구하는 `x-team-id` / `x-agent-id` /
   `x-task-id` 를 여기서 붙여 세션 초기화 폼을 건너뛴다.
2. **`/v1/models`** — MemoryProxy 화이트리스트에 없어 404 가 난다. cliproxy 것을 그대로 내준다.

## 설치

```bash
cp .env.example .env && $EDITOR .env     # S3 / cliproxy 값 채우기 (sqld 는 기본값 그대로)
docker compose up -d core                # 커널 먼저
./bootstrap.sh                           # admin/team/agent 생성 → .env 에 ID 기록
docker compose up -d                     # 전체 기동
```

클라이언트에는 `http://<host>:<EDGE_PORT>/v1` 을 base URL 로 준다.

## 상태가 어디에 있나

| | 위치 |
|---|---|
| team/user/agent/task/ACL | sqld `meta_*` |
| L0 대화 · L1 원자기억 · 벡터 | sqld `l0_*` / `l1_*` |
| Skill (본문 포함) | sqld `skills` / `skill_fts` / `skill_vec` |
| L2/L3 마크다운 · JSONL · checkpoint · 생성이력 · Skill 첨부 | S3 호환 |
| **컨테이너 로컬** | `.metadata/manifest.json` 뿐 (진단용, 재생성됨) |

→ **core 컨테이너는 날려도 된다.** 다시 띄우면 같은 기억을 본다. 다만 sqld 를
자체 호스팅하면서 `sqld-data` 볼륨이 **유일한 원본**이 됐다 — 이건 백업 대상이다
(`docker compose --profile backup run --rm backup`). `proxy-data` 볼륨은 세션
초기화 상태만 들고 있어 유실되면 세션 폼을 다시 탈 뿐이다.

## 주의

- **`GATEWAY_API_KEY` 를 반드시 채운다.** 비우면 데이터 평면이 아무 Bearer 나 통과시킨다.
- **`AGENT_ID` 를 머신별로 나누지 않는다.** L2/L3 페르소나의 정체성이 `(teamId, agentId)`
  라 나누면 인격이 쪼개진다.
- **벡터 테이블에 `WHERE` 없는 `DELETE` 를 쓰지 않는다.** 벡터 인덱스가 깨진다
  (`REINDEX` 로 복구). 자세한 건 `docs/11-LIBSQL-MEMORY-STORE.md` 부록 2.
- **Oracle Object Storage** 를 쓸 경우 연합(SAML) 사용자가 아니라 **로컬 사용자**에
  customer secret key 를 만들어야 하고, 전파에 2분+ 걸린다.


## 포터블 구성 (sqld + core)

`docker-compose.portable.yml` — 컨테이너 둘뿐이다. 운영 구성과 다른 점:

| | 운영 (`docker-compose.yml`) | 포터블 (`docker-compose.portable.yml`) |
|---|---|---|
| 서비스 | edge · proxy · core · sqld | core · sqld |
| 네트워크 | `network_mode: host` (cliproxy 가 wg0 전용 바인딩) | bridge — macOS/Windows 에서도 뜬다 |
| L2/L3 저장 | S3 호환 필수 | `core-data` 볼륨 (S3 env 가 비면 core 가 `LocalStorageBackend` 로 떨어진다 — `gateway/server.ts:626`) |
| 클라이언트 진입 | edge `:8090/v1` (OpenAI 호환) | core `:8420/v3/*` 직결 |

외부에서 받아야 하는 것은 둘뿐이다: **LLM 엔드포인트**(L1~L3 추출)와
**임베딩 엔드포인트**(회상). 한국어는 FTS5 가 음절로 쪼개져 벡터 없이는 회상이
사실상 안 되므로 임베딩은 선택이 아니다 (`docs/06-M0-RESULT.md` F6).

```bash
cp .env.portable.example .env.portable && $EDITOR .env.portable

export COMPOSE_FILE=docker-compose.portable.yml ENV_FILE=.env.portable
export COMPOSE_ENV_FILES=.env.portable

docker compose up -d core     # sqld 는 depends_on 으로 따라온다
./bootstrap.sh                # admin/team/agent/task 생성 → .env.portable 에 ID 기록
```

호출은 `x-tdai-service-id` 헤더가 필수다 (없으면 `missing_instance_id` 400):

```bash
curl -X POST http://127.0.0.1:8420/v3/meta/auth/verify \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer $GATEWAY_API_KEY" \
  -H "x-tdai-service-id: default" \
  -d "{\"user_key\":\"$(cat .admin-key)\"}"
```

상태는 `sqld-data`(메타·L0/L1·벡터·Skill)와 `core-data`(L2/L3)에 남는다.
**이 두 볼륨이 기억 전체다** — 다른 머신으로 옮기려면 이것만 들고 가면 된다.

## 배포

이미지는 CI 가 빌드해 ghcr 에 올린다 (`.github/workflows/build-images.yml`).
**호스트에서 빌드하지 않는다** — 예전에는 소스를 tar 로 밀어넣고 거기서
빌드해서, 레포와 배포본이 파일 단위로 어긋날 수 있었고 "지금 도는 게 어느
커밋인가" 에 답할 방법이 없었다. 이제 이미지 태그가 곧 커밋이다.

```bash
# 배포 호스트에 필요한 것은 이 MemoryStack/ 디렉터리와 .env 뿐이다.
# MemoryCore/ · MemoryProxy/ 소스 트리는 필요 없다.
sed -i "s|^IMAGE_TAG=.*|IMAGE_TAG=$(git rev-parse HEAD)|" .env
docker compose pull
docker compose up -d
```

`IMAGE_TAG` 는 커밋 SHA 를 넣는다. `latest` 도 되지만 그러면 다시 "어느
커밋인지" 를 잃는다. **롤백은 이 한 줄을 옛 SHA 로 바꾸고 pull 하면 끝이다.**

확인:

```bash
docker inspect ghcr.io/rockheung/memory-core-libsql:$TAG \
  --format '{{index .Config.Labels "org.opencontainers.image.revision"}}'
```

두 이미지 모두 upstream 이미지를 베이스로 쓰지 않는다. `node:22-bookworm-slim`
위에 esbuild 단일 번들 하나를 얹고, 번들에 못 넣는 네이티브 모듈만 런타임
스테이지에 설치한다. 그래서 최종 이미지에는 `.ts` 소스도 `tsx` 도 없다.

이미지는 public 이다 — 레포가 public 이라 소스가 이미 공개돼 있고, 이미지에
자격증명은 들어가지 않는다(설정은 전부 런타임 `.env`). 그래서 배포 호스트가
ghcr 에 로그인할 필요가 없다.
