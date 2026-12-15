#!/usr/bin/env bash
# Compares Erlang VM settings for the app container: idle memory and CPU,
# then memory, CPU per event and throughput under a short ingest load.
#
#   bench/vmtune.sh <compose-file> "name|ENV=value ENV2=value" ...
set -euo pipefail

COMPOSE_FILE=$1; shift
HERE=$(cd "$(dirname "$0")" && pwd)
DOMAIN=bench.example.com
BASE=http://localhost:8000
export COMPOSE_PROJECT_NAME=vmtune

cid() { docker compose -f "$COMPOSE_FILE" -f /tmp/vm-override.yml ps -q "$1"; }
dc() { docker compose -f "$COMPOSE_FILE" -f /tmp/vm-override.yml "$@"; }
cpu_usec() { docker exec "$(cid "$1")" sh -c "grep usage_usec /sys/fs/cgroup/cpu.stat | cut -d' ' -f2"; }
mem_mb() {
  docker exec "$(cid "$1")" sh -c '
    cur=$(cat /sys/fs/cgroup/memory.current)
    inact=$(grep "^inactive_file " /sys/fs/cgroup/memory.stat | cut -d" " -f2)
    echo $(( (cur - inact) / 1048576 ))'
}
beam_rss_mb() {
  docker exec "$(cid plausible)" sh -c 'pid=$(pidof beam.smp); echo $(( $(grep VmRSS /proc/$pid/status | tr -s " " | cut -d" " -f2) / 1024 ))'
}
wait_ready() { for i in $(seq 1 120); do curl -fsS "$BASE/api/system/health/ready" >/dev/null 2>&1 && return 0; sleep 2; done; dc logs --tail 100 plausible; return 1; }

printf '| variant | idle RSS MB | idle CPU %% | idle PG MB | load rps | app CPU us/event | peak RSS MB | after-load RSS MB |\n|---|---:|---:|---:|---:|---:|---:|---:|\n' > "$HERE/results/vmtune.md"

for spec in "$@"; do
  name=${spec%%|*}; envs=${spec#*|}
  {
    echo "services:"
    echo "  plausible:"
    echo "    environment:"
    echo "      VMTUNE_VARIANT: \"$name\""
    for kv in $envs; do echo "      ${kv%%=*}: \"$(echo "${kv#*=}" | tr '~' ' ')\""; done
  } > /tmp/vm-override.yml
  echo "=== variant $name"; cat /tmp/vm-override.yml
  dc down >/dev/null 2>&1 || true
  dc up -d postgres plausible
  wait_ready
  if [ -z "$(dc exec -T postgres psql -U plausible -d plausible -tAc "SELECT id FROM sites WHERE domain = '$DOMAIN'" | tr -d '[:space:]')" ]; then
    dc exec -T plausible /app/bin/plausible rpc '
      pw = "Bench-password-123456"
      user = Plausible.Repo.insert!(Plausible.Auth.User.new(%{name: "Bench", email: "bench@example.com", password: pw, password_confirmation: pw}))
      {:ok, _} = Plausible.Sites.create(user, %{"domain" => "'"$DOMAIN"'", "timezone" => "UTC"})
    '
    dc restart plausible; wait_ready
  fi
  sleep 60
  c0=$(cpu_usec plausible); sleep 60; c1=$(cpu_usec plausible)
  idle_rss=$(beam_rss_mb); idle_cpu=$(awk "BEGIN { printf \"%.2f\", ($c1 - $c0) / 600000 }"); idle_pg=$(mem_mb postgres)
  rm -f /tmp/vm-stop /tmp/vm-peak
  ( max=0; while [ ! -f /tmp/vm-stop ]; do m=$(beam_rss_mb 2>/dev/null || echo 0); [ "$m" -gt "$max" ] && max=$m && echo "$max" > /tmp/vm-peak; sleep 1; done ) &
  a0=$(cpu_usec plausible)
  docker run --rm --network host -u "$(id -u)" -v "$HERE:/bench" grafana/k6:1.4.2 run --quiet \
    --summary-export /bench/results/vmtune-k6.json -e BASE="$BASE" -e DOMAIN="$DOMAIN" -e VUS=32 -e SECS=45 \
    /bench/ingest.js > /dev/null 2>&1 || true
  a1=$(cpu_usec plausible); touch /tmp/vm-stop; wait || true
  reqs=$(python3 -c 'import json,sys; print(int(json.load(open(sys.argv[1]))["metrics"]["http_reqs"]["count"]))' "$HERE/results/vmtune-k6.json")
  rps=$(python3 -c 'import json,sys; print(round(json.load(open(sys.argv[1]))["metrics"]["http_reqs"]["rate"]))' "$HERE/results/vmtune-k6.json")
  sleep 30
  after=$(beam_rss_mb)
  line="| $name | $idle_rss | $idle_cpu | $idle_pg | $rps | $(( (a1 - a0) / (reqs > 0 ? reqs : 1) )) | $(cat /tmp/vm-peak) | $after |"
  echo "$line" | tee -a "$HERE/results/vmtune.md"
  dc exec -T plausible /app/bin/plausible rpc '
    m = :erlang.memory()
    IO.puts("erlang.memory MB: " <> Enum.map_join(m, " ", fn {k, v} -> "#{k}=#{Float.round(v / 1_048_576, 1)}" end))
    IO.puts("processes=#{:erlang.system_info(:process_count)}")
    Process.list()
    |> Enum.map(fn p -> {p, Process.info(p, [:memory, :registered_name, :dictionary, :message_queue_len])} end)
    |> Enum.reject(fn {_, i} -> is_nil(i) end)
    |> Enum.sort_by(fn {_, i} -> -i[:memory] end) |> Enum.take(8)
    |> Enum.each(fn {p, i} ->
      name = case i[:registered_name] do [] -> inspect(i[:dictionary][:"$initial_call"]); n -> inspect(n) end
      IO.puts("  #{inspect(p)} #{name} #{Float.round(i[:memory] / 1_048_576, 2)} MB q=#{i[:message_queue_len]}")
    end)
    :ets.all()
    |> Enum.map(fn t -> {:ets.info(t, :name), (:ets.info(t, :memory) || 0) * 8} end)
    |> Enum.sort_by(&elem(&1, 1), :desc) |> Enum.take(6)
    |> Enum.each(fn {n, b} -> IO.puts("  ets #{inspect(n)} #{Float.round(b / 1_048_576, 2)} MB") end)
  ' || true
done
dc down >/dev/null 2>&1 || true
cat "$HERE/results/vmtune.md"
