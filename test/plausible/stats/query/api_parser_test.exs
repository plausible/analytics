defmodule Plausible.Stats.Query.ApiParserTest do
  use Plausible.DataCase
  import Plausible.Stats.Query.ApiParser

  test "parses 24h date_range shorthand" do
    params = %{
      "site_id" => "example.com",
      "metrics" => ["visitors"],
      "date_range" => "24h"
    }

    assert {:ok, parsed} = parse(params)
    assert parsed.input_date_range == :"24h"
  end
end
