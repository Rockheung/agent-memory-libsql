#!/usr/bin/env bash
# 최초 1회: admin / team / agent 를 만들고 env 파일에 ID 를 채운다.
#
# core 만 먼저 띄운 상태에서 실행한다:
#   docker compose up -d core
#   ./bootstrap.sh
#   docker compose up -d
#
# 포터블 구성(sqld + core)에서는 compose 파일과 env 파일을 넘긴다:
#   export COMPOSE_FILE=docker-compose.portable.yml ENV_FILE=.env.portable
#   docker compose --env-file "$ENV_FILE" up -d core && ./bootstrap.sh
#
# 멱등하지 않다 — init-admin 은 빈 DB 를 요구하므로 재실행하려면 Turso 를 비워야 한다.
set -euo pipefail
cd "$(dirname "$0")"
ENV_FILE="${ENV_FILE:-.env}"
[ -f "$ENV_FILE" ] || { echo "먼저 cp .env.example $ENV_FILE 후 값을 채우세요"; exit 1; }
set -a; . "./$ENV_FILE"; set +a

PORT="${EDGE_PORT:-8090}"
# core 는 외부에 노출되지 않으므로 컨테이너 안에서 호출한다
api() { docker compose exec -T core sh -c "curl -sS --max-time 20 -X POST \
  -H 'Content-Type: application/json' -H 'x-tdai-service-id: ${SPACE_ID:-default}' \
  -H 'Authorization: Bearer ${GATEWAY_API_KEY}' ${2:+-H \"x-tdai-user-key: $2\"} \
  -d '$3' http://127.0.0.1:8420$1"; }

echo "1) admin 생성"
ADMIN=$(api /v3/internal/meta/user/init-admin "" "{\"username\":\"admin\"}")
UKEY=$(echo "$ADMIN" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("data",{}).get("user_key",""))')
UID_=$(echo "$ADMIN" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("data",{}).get("user_id",""))')
[ -n "$UKEY" ] || { echo "   실패: $ADMIN"; echo "   (이미 admin 이 있으면 Turso 의 meta_* 를 비워야 한다 — 단 WHERE 1=1 로!)"; exit 1; }
umask 077; printf '%s' "$UKEY" > .admin-key
echo "   user_id=$UID_  (user_key → .admin-key)"

echo "2) team 생성"
TEAM=$(api /v3/meta/team/create "$UKEY" "{\"name\":\"${TEAM_NAME:-rock}\",\"owner_user_id\":\"$UID_\"}")
TID=$(echo "$TEAM" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("data",{}).get("team_id",""))')
echo "   team_id=$TID"

echo "3) agent 생성"
AGENT=$(api /v3/meta/agent/create "$UKEY" "{\"team_id\":\"$TID\",\"name\":\"${AGENT_NAME:-rock-agent}\",\"owner_user_id\":\"$UID_\"}")
AID=$(echo "$AGENT" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("data",{}).get("agent_id",""))')
echo "   agent_id=$AID"

echo "4) task 생성"
# 세션 초기화 폼을 건너뛰려면 x-task-id 까지 있어야 한다 (headerAutoSelect 는
# team/agent/task 를 모두 본다). 실제 태스크 관리를 안 할 거라도 기본 태스크가 하나 필요하다.
TASK=$(api /v3/meta/task/create "$UKEY" "{\"team_id\":\"$TID\",\"creator_user_id\":\"$UID_\",\"title\":\"${TASK_TITLE:-default}\"}")
TSKID=$(echo "$TASK" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("data",{}).get("task_id",""))')
echo "   task_id=$TSKID"

echo "5) $ENV_FILE 갱신"
python3 - "$TID" "$AID" "$TSKID" "$ENV_FILE" <<'PY'
import re, sys
tid, aid, tsk, envf = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
s = open(envf, encoding="utf-8").read()
s = re.sub(r'^TEAM_ID=.*$',  f'TEAM_ID={tid}',  s, flags=re.M)
s = re.sub(r'^AGENT_ID=.*$', f'AGENT_ID={aid}', s, flags=re.M)
s = re.sub(r'^TASK_ID=.*$',  f'TASK_ID={tsk}',  s, flags=re.M)
open(envf,"w",encoding="utf-8").write(s)
PY
echo
echo "완료. 이제:  docker compose up -d"
if [ -n "${CORE_PORT:-}" ]; then
  echo "core 직결:  http://127.0.0.1:${CORE_PORT}/v3/*  (Authorization: Bearer \$GATEWAY_API_KEY)"
else
  echo "클라이언트 base URL:  http://<host>:${PORT}/v1"
fi
