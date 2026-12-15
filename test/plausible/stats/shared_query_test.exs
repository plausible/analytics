defmodule Plausible.Stats.SharedQueryTest do
  use ExUnit.Case, async: true

  alias Plausible.Stats.SharedQuery

  defp key, do: {:test, make_ref()}

  test "concurrent callers of the same key share one execution" do
    key = key()
    counter = :counters.new(1, [])
    parent = self()

    fun = fn ->
      :counters.add(counter, 1, 1)
      send(parent, :started)
      Process.sleep(200)
      :result
    end

    tasks = for _ <- 1..10, do: Task.async(fn -> SharedQuery.fetch(key, 0, fun) end)

    assert Enum.map(tasks, &Task.await/1) == List.duplicate(:result, 10)
    assert :counters.get(counter, 1) == 1
  end

  test "a result is kept for its ttl and only then computed again" do
    key = key()
    counter = :counters.new(1, [])

    fun = fn ->
      :counters.add(counter, 1, 1)
      :counters.get(counter, 1)
    end

    assert SharedQuery.fetch(key, 100, fun) == 1
    assert SharedQuery.fetch(key, 100, fun) == 1
    Process.sleep(150)
    assert SharedQuery.fetch(key, 100, fun) == 2
  end

  test "with ttl 0 nothing is kept after the execution" do
    key = key()
    counter = :counters.new(1, [])

    fun = fn ->
      :counters.add(counter, 1, 1)
      :counters.get(counter, 1)
    end

    assert SharedQuery.fetch(key, 0, fun) == 1
    assert SharedQuery.fetch(key, 0, fun) == 2
  end

  test "when the running caller raises, waiting callers raise the same error" do
    key = key()
    parent = self()

    failing =
      Task.async(fn ->
        try do
          SharedQuery.fetch(key, 0, fn ->
            send(parent, :failing_started)
            Process.sleep(100)
            raise "boom"
          end)
        rescue
          e in RuntimeError -> {:raised, e.message}
        end
      end)

    assert_receive :failing_started

    waiting =
      Task.async(fn ->
        try do
          SharedQuery.fetch(key, 0, fn -> :not_run end)
        rescue
          e in RuntimeError -> {:raised, e.message}
        end
      end)

    assert Task.await(failing) == {:raised, "boom"}
    assert Task.await(waiting) == {:raised, "boom"}
    # nothing is left behind: the next caller runs the query
    assert SharedQuery.fetch(key, 0, fn -> :fresh end) == :fresh
  end

  test "when the running caller goes away, waiting callers run the query themselves" do
    key = key()
    parent = self()

    runner =
      spawn(fn ->
        SharedQuery.fetch(key, 0, fn ->
          send(parent, :runner_started)
          Process.sleep(:infinity)
        end)
      end)

    assert_receive :runner_started
    waiting = Task.async(fn -> SharedQuery.fetch(key, 0, fn -> :recovered end) end)
    Process.sleep(50)
    Process.exit(runner, :kill)

    assert Task.await(waiting) == :recovered
  end

  test "invalidate_site/1 drops a site's cached results" do
    site_id = System.unique_integer([:positive])
    key = {site_id, "some query"}
    counter = :counters.new(1, [])

    fun = fn ->
      :counters.add(counter, 1, 1)
      :counters.get(counter, 1)
    end

    assert SharedQuery.fetch(key, 60_000, fun) == 1
    assert SharedQuery.fetch(key, 60_000, fun) == 1
    SharedQuery.invalidate_site(site_id)
    assert SharedQuery.fetch(key, 60_000, fun) == 2
  end

  test "within the stale window an expired result is served while one background run refreshes it" do
    key = key()
    counter = :counters.new(1, [])
    parent = self()

    fun = fn ->
      :counters.add(counter, 1, 1)
      n = :counters.get(counter, 1)
      send(parent, {:ran, n})
      Process.sleep(50)
      n
    end

    assert SharedQuery.fetch(key, 50, fun, 5_000) == 1
    assert_receive {:ran, 1}
    Process.sleep(80)

    # expired: the old result comes back at once, from several callers, and
    # a single refresh runs in the background
    assert SharedQuery.fetch(key, 50, fun, 5_000) == 1
    assert SharedQuery.fetch(key, 50, fun, 5_000) == 1
    assert_receive {:ran, 2}
    refute_receive {:ran, 3}, 100

    assert SharedQuery.fetch(key, 50, fun, 5_000) == 2
  end

  test "past the stale window the query runs again in the foreground" do
    key = key()
    counter = :counters.new(1, [])

    fun = fn ->
      :counters.add(counter, 1, 1)
      :counters.get(counter, 1)
    end

    assert SharedQuery.fetch(key, 20, fun, 30) == 1
    Process.sleep(80)
    assert SharedQuery.fetch(key, 20, fun, 30) == 2
  end

  @tag capture_log: true
  test "a failing background refresh keeps the stale result" do
    key = key()
    parent = self()

    assert SharedQuery.fetch(key, 20, fn -> :old end, 5_000) == :old
    Process.sleep(40)

    assert SharedQuery.fetch(
             key,
             20,
             fn ->
               send(parent, :refresh_ran)
               raise "boom"
             end,
             5_000
           ) == :old

    assert_receive :refresh_ran
    Process.sleep(20)
    assert SharedQuery.fetch(key, 20, fn -> :new end, 5_000) == :old
  end

  test "invalidate_site/1 also drops stale results and a running refresh" do
    site_id = System.unique_integer([:positive])
    key = {site_id, "stale query"}
    parent = self()

    assert SharedQuery.fetch(key, 20, fn -> :before end, 5_000) == :before
    Process.sleep(40)

    assert SharedQuery.fetch(
             key,
             20,
             fn ->
               send(parent, :refresh_started)
               Process.sleep(100)
               :computed_before_invalidation
             end,
             5_000
           ) == :before

    assert_receive :refresh_started
    SharedQuery.invalidate_site(site_id)
    Process.sleep(150)

    assert SharedQuery.fetch(key, 20, fn -> :after end, 5_000) == :after
  end
end
