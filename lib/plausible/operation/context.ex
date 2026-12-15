defmodule Plausible.Operation.Context do
  @moduledoc """
  Who runs an operation, on which site and through which `interface`. `team` is the team the credential
  is scoped to, `nil` for legacy API keys. The site and roles come from
  `Plausible.Sites.get_with_roles/3`.
  """

  defstruct [
    :user,
    :team,
    :site,
    :team_role,
    :guest_role,
    :now,
    interface: :rest,
    super_admin?: false,
    debug_metadata: %{}
  ]

  @type interface() :: :rest | :mcp

  @type t() :: %__MODULE__{
          user: Plausible.Auth.User.t() | nil,
          team: Plausible.Teams.Team.t() | nil,
          site: Plausible.Site.t() | nil,
          team_role: atom() | nil,
          guest_role: atom() | nil,
          now: DateTime.t() | nil,
          interface: interface(),
          super_admin?: boolean(),
          debug_metadata: map()
        }
end
