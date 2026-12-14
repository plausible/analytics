#!/usr/bin/env bash
# Profiles ingestion: own time per function under a k6 load (no seeding).
#   bench/profile.sh <compose-file>
set -euo pipefail
COMPOSE_FILE=$1
HERE=$(cd "$(dirname "$0")" && pwd)
DOMAIN=bench.example.com
BASE=http://localhost:8000
export COMPOSE_PROJECT_NAME=profile
dc() { docker compose -f "$COMPOSE_FILE" "$@"; }
rpc() { dc exec -T plausible /app/bin/plausible rpc "$1"; }
mkdir -p "$HERE/results"
dc up -d
for i in $(seq 1 120); do curl -fsS "$BASE/api/system/health/ready" >/dev/null 2>&1 && break; sleep 2; done
rpc '
  pw = "Bench-password-123456"
  user = Plausible.Repo.insert!(Plausible.Auth.User.new(%{name: "Bench", email: "bench@example.com", password: pw, password_confirmation: pw}))
  {:ok, _} = Plausible.Sites.create(user, %{"domain" => "'"$DOMAIN"'", "timezone" => "UTC"})
'
dc restart plausible
for i in $(seq 1 120); do curl -fsS "$BASE/api/system/health/ready" >/dev/null 2>&1 && break; sleep 2; done
docker run --rm --network host -v "$HERE:/bench" grafana/k6:1.4.2 run --quiet \
  -e BASE="$BASE" -e DOMAIN="$DOMAIN" -e VUS=16 -e SECS=30 /bench/ingest.js > /dev/null 2>&1 &
sleep 12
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
dc down -v >/dev/null 2>&1 || true
