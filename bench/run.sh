#!/usr/bin/env bash
# Measures one Plausible build against the shared benchmark database.
#
#   bench/run.sh <label> <compose-file>
#
# The compose file must use the image to test. The first run creates the site
# and seeds it (bench/seed.sql); later runs reuse the same Postgres volume, so
# they also exercise in-place migrations. Results go to bench/results/<label>.json
# and a human-readable log to stdout.
set -euo pipefail

LABEL=$1
COMPOSE_FILE=$2
HERE=$(cd "$(dirname "$0")" && pwd)
OUT="$HERE/results"
mkdir -p "$OUT"
DOMAIN=${BENCH_DOMAIN:-bench.example.com}
SESSIONS=${BENCH_SESSIONS:-2000000}
DAYS=${BENCH_DAYS:-365}
BASE=http://localhost:8000
RUNS=${BENCH_RUNS:-3}
export COMPOSE_PROJECT_NAME=bench

dc() { docker compose -f "$COMPOSE_FILE" "$@"; }
psqlc() { dc exec -T postgres psql -U plausible -d plausible -v ON_ERROR_STOP=1 "$@"; }
rpc() { dc exec -T plausible /app/bin/plausible rpc "$1"; }
cid() { dc ps -q "$1"; }

# cgroup v2 counters, read from inside the container (private cgroup namespace)
cpu_usec() { docker exec "$(cid "$1")" sh -c "grep usage_usec /sys/fs/cgroup/cpu.stat | cut -d' ' -f2"; }
# what `docker stats` reports: memory.current minus inactive file cache, in MB
mem_mb() {
  docker exec "$(cid "$1")" sh -c '
    cur=$(cat /sys/fs/cgroup/memory.current)
    inact=$(grep "^inactive_file " /sys/fs/cgroup/memory.stat | cut -d" " -f2)
    echo $(( (cur - inact) / 1048576 ))'
}
beam_rss_mb() {
  docker exec "$(cid plausible)" sh -c 'pid=$(pidof beam.smp || pidof plausible-rs || echo 1); echo $(( $(grep VmRSS /proc/$pid/status | tr -s " " | cut -d" " -f2) / 1024 ))'
}
is_rust_app() {
  docker exec "$(cid plausible)" sh -c 'test -x /plausible-rs' 2>/dev/null
}

json=()
put() { json+=("\"$1\": $2"); echo "  $1 = $2"; }

echo "=== [$LABEL] starting"
dc up -d
for i in $(seq 1 120); do
  if curl -fsS "$BASE/api/system/health/ready" >/dev/null 2>&1; then break; fi
  sleep 2
  if [ "$i" = 120 ]; then dc logs --tail 200 plausible; exit 1; fi
done
echo "=== [$LABEL] ready after ~$((i * 2))s"

site_id=$(psqlc -tAc "SELECT id FROM sites WHERE domain = '$DOMAIN'" | tr -d '[:space:]')
if [ -z "$site_id" ]; then
  echo "=== creating site and seeding $SESSIONS sessions over $DAYS days"
  if is_rust_app; then
    dc exec -T plausible /plausible-rs create-site "$DOMAIN" Europe/Berlin --public --bench-goals
  else
    rpc '
      pw = "Bench-password-123456"
      user = Plausible.Repo.insert!(Plausible.Auth.User.new(%{name: "Bench", email: "bench@example.com", password: pw, password_confirmation: pw}))
      {:ok, %{site: site}} = Plausible.Sites.create(user, %{"domain" => "'"$DOMAIN"'", "timezone" => "Europe/Berlin"})
      {:ok, _} = Plausible.Goals.create(site, %{"event_name" => "Signup"})
      {:ok, _} = Plausible.Goals.create(site, %{"page_path" => "/pricing"})
      IO.puts("site #{site.id}")
    '
  fi
  site_id=$(psqlc -tAc "SELECT id FROM sites WHERE domain = '$DOMAIN'" | tr -d '[:space:]')
  start=$(date +%s)
  dc exec -T postgres psql -U plausible -d plausible -v site_id="$site_id" -v sessions="$SESSIONS" \
    -v days="$DAYS" -v domain="$DOMAIN" -f - < "$HERE/seed.sql" | grep -E "^(INSERT|SELECT|Time|ERROR)| [0-9]+ \| " || true
  echo "  seeded in $(( $(date +%s) - start ))s"
  # caches (sites, shields) refresh within a minute; restart to pick it all up now
  dc restart plausible
  for i in $(seq 1 120); do curl -fsS "$BASE/api/system/health/ready" >/dev/null 2>&1 && break; sleep 2; done
fi
put site_id "$site_id"

if [ -z "${BENCH_ONLY_CAPTURE:-}" ]; then
# ---------------------------------------------------------------- idle
echo "=== [$LABEL] idle (settle 90s, then sample 60s)"
sleep 90
a0=$(cpu_usec plausible); p0=$(cpu_usec postgres)
max_app=0; sum_app=0; n=0
for i in $(seq 1 12); do
  m=$(mem_mb plausible); sum_app=$((sum_app + m)); n=$((n + 1)); [ "$m" -gt "$max_app" ] && max_app=$m
  sleep 5
done
a1=$(cpu_usec plausible); p1=$(cpu_usec postgres)
put idle_app_mem_mb "$((sum_app / n))"
put idle_app_beam_rss_mb "$(beam_rss_mb)"
put idle_pg_mem_mb "$(mem_mb postgres)"
put idle_app_cpu_pct "$(awk "BEGIN { printf \"%.2f\", ($a1 - $a0) / 600000 }")"
put idle_pg_cpu_pct "$(awk "BEGIN { printf \"%.2f\", ($p1 - $p0) / 600000 }")"

if is_rust_app; then
  echo "--- Native process memory breakdown"
  docker exec "$(cid plausible)" sh -c '
    pid=$(pidof plausible-rs || echo 1)
    grep -E "^(VmPeak|VmSize|VmHWM|VmRSS|RssAnon|RssFile|RssShmem|Threads):" /proc/$pid/status || true
    cat /proc/$pid/smaps_rollup 2>/dev/null || true
    echo "--- cgroup memory.stat ---"
    grep -E "^(anon|file|inactive_file|active_file|slab|kernel) " /sys/fs/cgroup/memory.stat || true
  ' || true
else
echo "--- BEAM memory breakdown"
rpc '
  m = :erlang.memory()
  IO.puts("erlang.memory MB: " <> Enum.map_join(m, " ", fn {k, v} -> "#{k}=#{Float.round(v / 1_048_576, 1)}" end))
  IO.puts("processes=#{:erlang.system_info(:process_count)} schedulers=#{:erlang.system_info(:schedulers_online)} dirty_cpu=#{:erlang.system_info(:dirty_cpu_schedulers_online)} dirty_io=#{:erlang.system_info(:dirty_io_schedulers)}")
  IO.puts("top ETS tables (MB):")
  :ets.all()
  |> Enum.map(fn t -> {:ets.info(t, :name), (:ets.info(t, :memory) || 0) * :erlang.system_info(:wordsize)} end)
  |> Enum.sort_by(&elem(&1, 1), :desc) |> Enum.take(12)
  |> Enum.each(fn {n, b} -> IO.puts("  #{inspect(n)} #{Float.round(b / 1_048_576, 2)}") end)
  IO.puts("top processes by memory (MB):")
  Process.list()
  |> Enum.map(fn p -> {p, Process.info(p, [:memory, :registered_name, :initial_call, :dictionary])} end)
  |> Enum.reject(fn {_, i} -> is_nil(i) end)
  |> Enum.sort_by(fn {_, i} -> -i[:memory] end) |> Enum.take(12)
  |> Enum.each(fn {p, i} ->
    name = case i[:registered_name] do [] -> inspect(i[:dictionary][:"$initial_call"] || i[:initial_call]); n -> inspect(n) end
    IO.puts("  #{inspect(p)} #{name} #{Float.round(i[:memory] / 1_048_576, 2)}")
  end)
  IO.puts("applications: " <> Enum.map_join(Application.started_applications(), " ", &elem(&1, 0)))
' || true
fi

fi

# ---------------------------------------------------------------- dashboard
echo "=== [$LABEL] dashboard queries (median of $RUNS after 1 warm-up)"
endpoints=(top-stats main-graph sources channels pages entry-pages exit-pages countries regions cities browsers operating-systems screen-sizes conversions)
enc() { python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1]))' "$1"; }
f_source=$(enc '[["is","visit:source",["Google"]]]')
f_page=$(enc '[["is","event:page",["/pricing"]]]')
variants=("30d|period=30d" "12mo|period=12mo" "30d_source|period=30d&filters=$f_source" "12mo_page|period=12mo&filters=$f_page")

url_for() {
  local ep=$1 q=$2
  case $ep in
    main-graph) echo "$BASE/api/stats/$DOMAIN/main-graph?$q&metric=visitors&interval=$([[ $q == period=12mo* ]] && echo month || echo day)" ;;
    top-stats) echo "$BASE/api/stats/$DOMAIN/top-stats?$q" ;;
    *) echo "$BASE/api/stats/$DOMAIN/$ep?$q&limit=9" ;;
  esac
}
timed() { curl -s -o /dev/null -w '%{http_code} %{time_total}' --max-time 120 "$1"; }
median() { sort -n | awk '{a[NR]=$1} END { if (NR % 2) print a[(NR+1)/2]; else print (a[NR/2] + a[NR/2+1]) / 2 }'; }

capture_sql() {
  echo "=== [$LABEL] capturing dashboard SQL"
  # a per-database setting beats the server's -c flag; new connections only
  psqlc -qc "ALTER DATABASE plausible SET log_min_duration_statement = 0" >/dev/null
  dc restart plausible >/dev/null 2>&1
  for i in $(seq 1 120); do curl -fsS "$BASE/api/system/health/ready" >/dev/null 2>&1 && break; sleep 2; done
  sleep 5
  for v in "${variants[@]}"; do
    q=${v#*|}
    for ep in "${endpoints[@]}"; do
      echo "### $ep ${v%%|*}"
      curl -s -o /dev/null -w "%{http_code} %{time_total}\n" "$(url_for "$ep" "$q")"
      sleep 0.3
      dc logs --no-log-prefix --since 3s postgres 2>&1 | grep -v "checkpoint\|^\s*$" || true
    done
  done > "$OUT/$LABEL-sql.log"
  psqlc -qc "ALTER DATABASE plausible RESET log_min_duration_statement" >/dev/null
  dc restart plausible >/dev/null 2>&1
  for i in $(seq 1 120); do curl -fsS "$BASE/api/system/health/ready" >/dev/null 2>&1 && break; sleep 2; done
  echo "  $(grep -c 'duration:' "$OUT/$LABEL-sql.log") statements captured"
}

if [ -n "${BENCH_CAPTURE_SQL:-}" ]; then capture_sql; fi
if [ -n "${BENCH_ONLY_CAPTURE:-}" ]; then dc stop; exit 0; fi

clear_cache() {
  if is_rust_app; then
    dc exec -T plausible /plausible-rs clear-cache >/dev/null 2>&1 || true
  else
    rpc 'if :ets.whereis(Plausible.Stats.SharedQuery) != :undefined, do: :ets.delete_all_objects(Plausible.Stats.SharedQuery)' >/dev/null 2>&1 || true
  fi
}
parallel_load() {
  local q=$1 s
  s=$(date +%s%N)
  for ep in "${endpoints[@]}"; do url_for "$ep" "$q"; done | xargs -P 16 -n 1 curl -s -o /dev/null --max-time 120
  echo $(( ($(date +%s%N) - s) / 1000000 ))
}

for v in "${variants[@]}"; do
  vname=${v%%|*}; q=${v#*|}
  # what a browser does: all panels at once. First with nothing cached...
  clear_cache
  put "dash_${vname}_cold_ms" "$(parallel_load "$q")"
  # ...then reloads
  walls=()
  for _ in $(seq 1 "$RUNS"); do walls+=("$(parallel_load "$q")"); done
  put "dash_${vname}_warm_ms" "$(printf '%s\n' "${walls[@]}" | median)"

  total=0; total_cold=0
  for ep in "${endpoints[@]}"; do
    url=$(url_for "$ep" "$q")
    clear_cache
    r=$(timed "$url"); code=${r%% *}
    if [ "$code" != 200 ]; then echo "  $vname $ep HTTP $code"; curl -s "$url" | head -c 300; echo; fi
    cold=$(awk "BEGIN { printf \"%d\", ${r#* } * 1000 }")
    ts=()
    for _ in $(seq 1 "$RUNS"); do r=$(timed "$url"); ts+=("${r#* }"); done
    med=$(printf '%s\n' "${ts[@]}" | median)
    ms=$(awk "BEGIN { printf \"%d\", $med * 1000 }")
    total=$((total + ms)); total_cold=$((total_cold + cold))
    put "q_${vname}_${ep//-/_}_cold_ms" "$cold"
    put "q_${vname}_${ep//-/_}_warm_ms" "$ms"
  done
  put "q_${vname}_sum_cold_ms" "$total_cold"
  put "q_${vname}_sum_warm_ms" "$total"
done

# ---------------------------------------------------------------- ingest
echo "=== [$LABEL] ingest (k6, ${BENCH_VUS:-32} VUs, ${BENCH_INGEST_SECS:-60}s)"
before=$(psqlc -tAc "SELECT count(*) FROM events_v2_raw WHERE site_id = $site_id" | tr -d '[:space:]')
a0=$(cpu_usec plausible); p0=$(cpu_usec postgres)
rm -f /tmp/bench-stop /tmp/bench-peak
( max=0; while [ ! -f /tmp/bench-stop ]; do m=$(beam_rss_mb 2>/dev/null || echo 0); [ "$m" -gt "$max" ] && max=$m && echo "$max" > /tmp/bench-peak; sleep 1; done ) &
docker run --rm --network host -u "$(id -u)" -v "$HERE:/bench" grafana/k6:1.4.2 run --quiet \
  --summary-export "/bench/results/$LABEL-k6.json" \
  -e BASE="$BASE" -e DOMAIN="$DOMAIN" -e VUS="${BENCH_VUS:-32}" -e SECS="${BENCH_INGEST_SECS:-60}" \
  /bench/ingest.js > "$OUT/$LABEL-k6.txt" 2>&1 || { cat "$OUT/$LABEL-k6.txt"; }
a1=$(cpu_usec plausible); p1=$(cpu_usec postgres)
touch /tmp/bench-stop; wait || true
sleep 8  # write buffers flush every 5s
after=$(psqlc -tAc "SELECT count(*) FROM events_v2_raw WHERE site_id = $site_id" | tr -d '[:space:]')
reqs=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1]))["metrics"]; print(int(d["http_reqs"]["count"]))' "$OUT/$LABEL-k6.json")
rps=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1]))["metrics"]; print(round(d["http_reqs"]["rate"]))' "$OUT/$LABEL-k6.json")
p95=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1]))["metrics"]; print(round(d["http_req_duration"]["p(95)"], 1))' "$OUT/$LABEL-k6.json")
fails=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1]))["metrics"]; print(d["http_req_failed"].get("passes", d["http_req_failed"].get("value", 0)))' "$OUT/$LABEL-k6.json")
stored=$((after - before))
put ingest_requests "$reqs"
put ingest_rps "$rps"
put ingest_p95_ms "$p95"
put ingest_failed "$fails"
put ingest_stored_events "$stored"
put ingest_app_cpu_us_per_event "$(( (a1 - a0) / (reqs > 0 ? reqs : 1) ))"
put ingest_pg_cpu_us_per_event "$(( (p1 - p0) / (reqs > 0 ? reqs : 1) ))"
put load_app_beam_rss_peak_mb "$(cat /tmp/bench-peak 2>/dev/null || echo 0)"
put after_load_app_mem_mb "$(mem_mb plausible)"
put after_load_pg_mem_mb "$(mem_mb postgres)"

# ---------------------------------------------------------------- disk
echo "=== [$LABEL] disk"
psqlc -qc "CHECKPOINT" >/dev/null
put disk_db_mb "$(psqlc -tAc "SELECT pg_database_size('plausible') / 1048576" | tr -d '[:space:]')"
put disk_events_mb "$(psqlc -tAc "SELECT coalesce(sum(pg_total_relation_size(relid)), 0) / 1048576 FROM pg_partition_tree('events_v2_raw')" | tr -d '[:space:]')"
put disk_sessions_mb "$(psqlc -tAc "SELECT coalesce(sum(pg_total_relation_size(relid)), 0) / 1048576 FROM pg_partition_tree('sessions_v2_raw')" | tr -d '[:space:]')"
psqlc -c "SELECT c.relname, pg_size_pretty(pg_total_relation_size(c.oid)) AS size FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = 'public' AND c.relkind IN ('r', 'm') ORDER BY pg_total_relation_size(c.oid) DESC LIMIT 15"
put image_mb "$(docker image inspect "$(docker inspect -f '{{.Image}}' "$(cid plausible)")" -f '{{.Size}}' | awk '{ printf "%d", $1 / 1048576 }')"

(IFS=,; echo "{${json[*]}}") | python3 -m json.tool > "$OUT/$LABEL.json"

if [ -n "${BENCH_PROFILE:-}" ] && ! is_rust_app; then
  echo "=== [$LABEL] profile of ingestion (tprof call_time, 5s under load)"
  docker run --rm --network host -v "$HERE:/bench" grafana/k6:1.4.2 run --quiet \
    -e BASE="$BASE" -e DOMAIN="$DOMAIN" -e VUS=16 -e SECS=25 /bench/ingest.js > /dev/null 2>&1 &
  sleep 8
  rpc '
    # eprof-style own time per function, with the tracing BIFs (the release
    # has no :tools application)
    :erlang.trace_pattern({:_, :_, :_}, true, [:call_time])
    :erlang.trace(:all, true, [:call])
    Process.sleep(5000)
    :erlang.trace(:all, false, [:call])
    rows =
      for {m, _} <- :code.all_loaded(),
          {f, a} <- (try do m.module_info(:functions) rescue _ -> [] end),
          {:call_time, [_ | _] = per_pid} <- [:erlang.trace_info({m, f, a}, :call_time)] do
        {c, us} = Enum.reduce(per_pid, {0, 0}, fn {_pid, c, s, us}, {c0, t0} -> {c0 + c, t0 + s * 1_000_000 + us} end)
        {{m, f, a}, c, us}
      end
    :erlang.trace_pattern({:_, :_, :_}, false, [:call_time])
    total = rows |> Enum.map(&elem(&1, 2)) |> Enum.sum() |> max(1)
    IO.puts("total traced time #{div(total, 1000)} ms")
    IO.puts("--- top modules (own time)")
    rows
    |> Enum.reduce(%{}, fn {{m, _, _}, _, t}, acc -> Map.update(acc, m, t, &(&1 + t)) end)
    |> Enum.sort_by(&(-elem(&1, 1))) |> Enum.take(40)
    |> Enum.each(fn {m, t} -> IO.puts("#{Float.round(t * 100 / total, 1)}%  #{inspect(m)}") end)
    IO.puts("--- top functions (own time)")
    rows |> Enum.sort_by(&(-elem(&1, 2))) |> Enum.take(60)
    |> Enum.each(fn {{m, f, a}, c, t} -> IO.puts("#{Float.round(t * 100 / total, 1)}%  #{inspect(m)}.#{f}/#{a}  calls=#{c}") end)
  ' || true
  wait || true
fi
dc logs --tail 30 plausible
dc stop
echo "=== [$LABEL] done"
