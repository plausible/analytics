defmodule Plausible.Operation.Context do
  @moduledoc """
  Who runs a `Plausible.Operation`, and on what.

    * `:user` - the user that the operation runs for.
    * `:team` - the team that the operation is limited to. `nil` means no limit,
      for example with a legacy API key.
    * `:site` - the site from the `site_id` input, or `nil` if there is none.
    * `:now` - overrides the current time in tests.
    * `:debug_metadata` - request details to log with ClickHouse queries.
  """

  @enforce_keys [:user]
  defstruct [:user, :team, :site, :now, debug_metadata: %{}]

  @type t() :: %__MODULE__{
          user: Plausible.Auth.User.t(),
          team: Plausible.Teams.Team.t() | nil,
          site: Plausible.Site.t() | nil,
          now: DateTime.t() | nil,
          debug_metadata: map()
        }
end
