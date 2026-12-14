defmodule Plausible.Shield.DeletedRulesTest do
  use Plausible.DataCase, async: true

  alias Plausible.Shield.{HostnameRuleCache, IPRuleCache, PageRuleCache}
  alias Plausible.Shields

  defp start_cache(cache, test, opts \\ []) do
    {:ok, _} =
      Supervisor.start_link([{cache, [cache_name: test, child_id: :"#{test}_id"] ++ opts}],
        strategy: :one_for_one,
        name: :"cache_supervisor_#{test}"
      )
  end

  test "a deleted page rule leaves the cache when the site has other page rules", %{test: test} do
    start_cache(PageRuleCache, test, ets_options: [:bag])
    site = insert(:site)
    {:ok, deleted} = Shields.add_page_rule(site, %{"page_path" => "/a"})
    {:ok, kept} = Shields.add_page_rule(site, %{"page_path" => "/b"})
    :ok = PageRuleCache.refresh_all(cache_name: test)

    :ok = Shields.remove_page_rule(site, deleted.id)
    :ok = PageRuleCache.refresh_all(cache_name: test)

    cached = PageRuleCache.get(site.domain, force?: true, cache_name: test) |> List.wrap()
    assert Enum.map(cached, & &1.id) == [kept.id]
  end

  test "a deleted hostname rule leaves the cache when the site has other hostname rules",
       %{test: test} do
    start_cache(HostnameRuleCache, test, ets_options: [:bag])
    site = insert(:site)
    {:ok, deleted} = Shields.add_hostname_rule(site, %{"hostname" => "a.example.com"})
    {:ok, kept} = Shields.add_hostname_rule(site, %{"hostname" => "b.example.com"})
    :ok = HostnameRuleCache.refresh_all(cache_name: test)

    :ok = Shields.remove_hostname_rule(site, deleted.id)
    :ok = HostnameRuleCache.refresh_all(cache_name: test)

    cached = HostnameRuleCache.get(site.domain, force?: true, cache_name: test) |> List.wrap()
    assert Enum.map(cached, & &1.id) == [kept.id]
  end

  test "deleting the last IP rule on the instance clears it from the cache", %{test: test} do
    start_cache(IPRuleCache, test)
    site = insert(:site)
    {:ok, rule} = Shields.add_ip_rule(site, %{"inet" => "203.0.113.7"})
    :ok = IPRuleCache.refresh_all(cache_name: test)

    :ok = Shields.remove_ip_rule(site, rule.id)
    :ok = IPRuleCache.refresh_all(cache_name: test)

    refute IPRuleCache.get({site.domain, "203.0.113.7"}, force?: true, cache_name: test)
  end
end
