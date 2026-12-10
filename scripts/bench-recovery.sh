#!/usr/bin/env bash
# Crash-recovery and queue-throughput benchmark for the PostgreSQL lease queue.
#
# Uses the project's own api and worker binaries, the built-in "fake" model provider
# (LINGUASTACK_E2E_FAKE_PROVIDER=true: no network, no paid API) and a throwaway PostgreSQL 17
# container on a random local port. Lease settings are the project defaults
# (LINGUASTACK_TASK_LEASE=2m, heartbeat every lease/3, poll interval 1 s).
#
#   scripts/bench-recovery.sh crash [runs]       kill -9 a worker mid-book, measure takeover
#   scripts/bench-recovery.sh term  [runs]       SIGTERM instead: graceful handoff
#   scripts/bench-recovery.sh throughput [runs]  4 books x 1000 paragraphs, zero-latency model,
#                                                worker concurrency 1 vs 4 (orchestration overhead)
#
# Needs: Docker, Go (the module pins its toolchain), curl, bc, python3.
# Env: KILL_AT (segments done before the kill, default 20), BENCH_DIR (work dir, default: temp).
# Results are appended to $BENCH_DIR/bench-<mode>.log. One crash run takes about 4 minutes.
set -euo pipefail

MODE=${1:?crash|term|throughput}
RUNS=${2:-1}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
HERE=${BENCH_DIR:-$(mktemp -d -t linguastack-bench.XXXXXX)}
BIN=$HERE/bin
PGC=linguastack-bench-pg-$$
ADDR=${BENCH_ADDR:-127.0.0.1:47611}
OUT=$HERE/bench-$MODE.log
echo "work dir: $HERE"

mkdir -p "$BIN"
(cd "$ROOT/backend" && go build -o "$BIN/" ./cmd/api ./cmd/worker)
docker run -d --rm --name "$PGC" --cpus=2 -e POSTGRES_USER=linguastack -e POSTGRES_PASSWORD=linguastack \
  -e POSTGRES_DB=linguastack -p 127.0.0.1::5432 postgres:17-alpine >/dev/null
until docker exec "$PGC" pg_isready -U linguastack -d linguastack >/dev/null 2>&1; do sleep 0.5; done
sleep 1
PGPORT=$(docker port "$PGC" 5432 | head -1 | sed 's/.*://')
{ echo "# $(date -u +%FT%TZ) commit=$(git -C "$ROOT" rev-parse --short HEAD) cpu=\"$(lscpu | sed -n 's/^Model name: *//p')\" go=$(cd "$ROOT/backend" && go env GOVERSION)"; } >>"$OUT"

psqlc() { docker exec "$PGC" psql -U linguastack -d "$1" -Atqc "$2"; }

fresh_db() {
  psqlc linguastack "DROP DATABASE IF EXISTS ls_bench" >/dev/null
  psqlc linguastack "CREATE DATABASE ls_bench" >/dev/null
}

common_env() {
  export LINGUASTACK_DATABASE_URL="postgres://linguastack:linguastack@127.0.0.1:$PGPORT/ls_bench?sslmode=disable"
  export LINGUASTACK_STORAGE_ROOT=$HERE/storage
  export LINGUASTACK_HTTP_ADDR=$ADDR
  export LINGUASTACK_SESSION_COOKIE_SECURE=false
  export LINGUASTACK_E2E_FAKE_PROVIDER=true
  export LINGUASTACK_REGISTER_PER_HOUR=0
  export LINGUASTACK_RATE_LIMIT_RPS=0
  export LINGUASTACK_SECRET_KEY=${LINGUASTACK_SECRET_KEY:-$(openssl rand -base64 32)}
}

book_md() { # $1 = paragraphs
  echo "# Chapter one"; echo
  for i in $(seq "$1"); do
    echo "Paragraph $i of the benchmark book. It has a [link](https://example.com/$i), some \`code_$i()\` and **bold** text so masking and validation run."
    echo
  done
}

start_api() {
  rm -rf "$HERE/storage"; mkdir -p "$HERE/storage"
  "$BIN/api" -migrate >/dev/null 2>&1
  "$BIN/api" >"$HERE/api.log" 2>&1 &
  API=$!
  for _ in $(seq 100); do curl -sf "http://$ADDR/api/health" >/dev/null && return; sleep 0.1; done
  echo "api did not start"; exit 1
}

# create_project <email> <paragraphs> -> prints project id
create_project() {
  local cj=$HERE/cj-$1 auth
  rm -f "$cj"
  auth="{\"email\":\"$1\",\"password\":\"bench password 123\"}"
  curl -sf -c "$cj" -b "$cj" -H 'content-type: application/json' -d "$auth" "http://$ADDR/api/auth/register" >/dev/null
  curl -sf -c "$cj" -b "$cj" -H 'content-type: application/json' -d "$auth" "http://$ADDR/api/auth/login" >/dev/null
  book_md "$2" > "$HERE/book-$1.md"
  local book cfg proj
  book=$(curl -sf -c "$cj" -b "$cj" -F "file=@$HERE/book-$1.md;filename=book.md" "http://$ADDR/api/books" | python3 -I -c 'import sys,json;print(json.load(sys.stdin)["id"])')
  cfg=$(curl -sf -c "$cj" -b "$cj" -H 'content-type: application/json' -d '{"provider_id":"fake","name":"fake"}' "http://$ADDR/api/provider-configs" | python3 -I -c 'import sys,json;print(json.load(sys.stdin)["id"])')
  proj=$(curl -sf -c "$cj" -b "$cj" -H 'content-type: application/json' \
    -d "{\"source_lang\":\"en\",\"target_lang\":\"ru\",\"provider_config_id\":\"$cfg\",\"model_id\":\"fake-1\"}" \
    "http://$ADDR/api/books/$book/translations" | python3 -I -c 'import sys,json;print(json.load(sys.stdin)["id"])')
  echo "$proj"
}

wait_done() { # $1 = sql condition on all projects
  for _ in $(seq 6000); do
    [ "$(psqlc ls_bench "SELECT count(*) FROM translation_projects WHERE status NOT IN ('completed','completed_with_warnings','failed')")" = 0 ] && return
    sleep 0.2
  done
  echo "timeout waiting for completion"; exit 1
}

recovery_run() { # $1 = signal (KILL|TERM)
  fresh_db; common_env
  export LINGUASTACK_E2E_FAKE_DELAY=500ms LINGUASTACK_MAX_BATCH_SEGMENTS=2 LINGUASTACK_WORKER_CONCURRENCY=1
  start_api
  local proj; proj=$(create_project "bench@example.com" 400)
  "$BIN/worker" >"$HERE/workerA.log" 2>&1 & local A=$!
  # let A translate a few batches
  until [ "$(psqlc ls_bench "SELECT segments_done FROM translation_projects WHERE id='$proj'")" -ge "${KILL_AT:-20}" ]; do sleep 0.1; done
  local holder; holder=$(psqlc ls_bench "SELECT locked_by FROM translation_tasks WHERE project_id='$proj'")
  local before; before=$(psqlc ls_bench "SELECT segments_done FROM translation_projects WHERE id='$proj'")
  local kill_db remain
  kill_db=$(psqlc ls_bench "SELECT extract(epoch FROM clock_timestamp())")
  remain=$(psqlc ls_bench "SELECT round(extract(epoch FROM locked_until - clock_timestamp())::numeric,2) FROM translation_tasks WHERE project_id='$proj'")
  local held; held=$(psqlc ls_bench "SELECT round(extract(epoch FROM clock_timestamp() - started_at)::numeric,1)||'s_held,lease_end_minus_start='||round(extract(epoch FROM locked_until - started_at)::numeric,1) FROM translation_tasks WHERE project_id='$proj'")
  kill -"$1" $A
  local t0; t0=$(date +%s.%N)
  wait $A 2>/dev/null || true
  local exit_s; exit_s=$(echo "$(date +%s.%N) - $t0" | bc)
  local after_stop; after_stop=$(psqlc ls_bench "SELECT status||' attempts='||attempts FROM translation_tasks WHERE project_id='$proj'")
  "$BIN/worker" >"$HERE/workerB.log" 2>&1 & local B=$!
  local reclaim_db
  while :; do
    r=$(psqlc ls_bench "SELECT coalesce(locked_by,'') <> '$holder' AND status='running', extract(epoch FROM clock_timestamp()) FROM translation_tasks WHERE project_id='$proj'")
    if [ "${r%%|*}" = t ]; then reclaim_db=${r#*|}; break; fi
    sleep 0.1
  done
  local att; att=$(psqlc ls_bench "SELECT attempts FROM translation_tasks WHERE project_id='$proj'")
  wait_done
  local done_db; done_db=$(psqlc ls_bench "SELECT extract(epoch FROM finished_at) FROM translation_projects WHERE id='$proj'")
  local stats; stats=$(psqlc ls_bench "SELECT status, segments_total, segments_done, segments_failed FROM translation_projects WHERE id='$proj'")
  local revs; revs=$(psqlc ls_bench "SELECT count(*), max(c) FROM (SELECT count(*) c FROM translation_segment_revisions GROUP BY segment_id) x")
  local task; task=$(psqlc ls_bench "SELECT status, attempts FROM translation_tasks WHERE project_id='$proj'")
  kill -TERM $B; wait $B 2>/dev/null || true
  kill -TERM $API; wait $API 2>/dev/null || true
  printf 'signal=%s held=[%s] segs_done_at_kill=%s lease_remaining_at_kill_s=%s workerA_exit_s=%.2f task_after_stop=[%s] reclaim_latency_s=%.2f attempts_on_reclaim=%s done_after_kill_s=%.2f project=[%s] revisions(count|max_per_segment)=[%s] task_final=[%s]\n' \
    "$1" "$held" "$before" "$remain" "$exit_s" "$after_stop" "$(echo "$reclaim_db - $kill_db" | bc)" "$att" "$(echo "$done_db - $kill_db" | bc)" "$stats" "$revs" "$task" | tee -a "$OUT"
}

throughput_run() { # $1 = concurrency, $2 = projects, $3 = paragraphs per book
  fresh_db; common_env
  export LINGUASTACK_E2E_FAKE_DELAY=0s LINGUASTACK_WORKER_CONCURRENCY=$1
  unset LINGUASTACK_MAX_BATCH_SEGMENTS
  start_api
  for p in $(seq "$2"); do create_project "user$p@example.com" "$3" >/dev/null; done
  local t0; t0=$(date +%s.%N)
  "$BIN/worker" >"$HERE/workerT.log" 2>&1 & local W=$!
  wait_done
  local wall; wall=$(echo "$(date +%s.%N) - $t0" | bc)
  local r; r=$(psqlc ls_bench "SELECT sum(segments_done), sum(provider_calls), round(extract(epoch FROM max(finished_at)-min(started_at))::numeric,2) FROM translation_projects")
  kill -TERM $W; wait $W 2>/dev/null || true
  kill -TERM $API; wait $API 2>/dev/null || true
  local segs=${r%%|*} rest=${r#*|}; local calls=${rest%%|*} dbspan=${rest#*|}
  printf 'concurrency=%s projects=%s paragraphs=%s segments=%s provider_calls=%s db_span_s=%s wall_incl_poll_s=%.2f segments_per_s=%.1f\n' \
    "$1" "$2" "$3" "$segs" "$calls" "$dbspan" "$wall" "$(echo "$segs / $dbspan" | bc -l)" | tee -a "$OUT"
}

trap 'kill ${API:-} 2>/dev/null || true; pkill -f "$BIN/worker" 2>/dev/null || true; docker rm -f "$PGC" >/dev/null 2>&1 || true' EXIT

case $MODE in
  crash) for _ in $(seq "$RUNS"); do recovery_run KILL; done ;;
  term)  for _ in $(seq "$RUNS"); do recovery_run TERM; done ;;
  throughput)
    for _ in $(seq "$RUNS"); do
      throughput_run 1 4 1000
      throughput_run 4 4 1000
    done ;;
esac
