defmodule Plausible.Auth.Access do
  @moduledoc """
  What a request's credential resolved to: the user, the team they act in,
  their role there, the granted scopes and, once resolved, the site.

  It's built once per request from an authenticated credential and user, so
  operations check it instead of querying the same rows again. The team comes
  with its subscription preloaded, and the site shares that team.

  The `require_*` checks don't depend on the interface. They return a reason
  and each interface decides how to report it.
  """

  alias Plausible.{Site, Sites, Teams}

  @type t :: %__MODULE__{
          credential: struct(),
          user: Plausible.Auth.User.t(),
          team: Teams.Team.t(),
          team_role: Teams.Membership.role(),
          scopes: [String.t()],
          site: Site.t() | nil
        }

  @enforce_keys [:credential, :user, :team, :team_role, :scopes]
  defstruct [:credential, :user, :team, :team_role, :scopes, site: nil]

  @doc """
  Builds access for `user` acting in the team with `team_id`, loading the
  team with its subscription and the user's role in it.
  """
  @spec resolve(struct(), Plausible.Auth.User.t(), pos_integer()) ::
          {:ok, t()} | {:error, :not_a_member}
  def resolve(credential, user, team_id) do
    with {:ok, membership} <- Teams.Memberships.get_with_team_and_subscription(team_id, user) do
      {:ok,
       %__MODULE__{
         credential: credential,
         user: user,
         team: membership.team,
         team_role: membership.role,
         scopes: credential.scopes
       }}
    end
  end

  @doc """
  Finds the team's site by domain and puts it on `access`, with `site.team`
  set to the team already loaded.

  Guests are not resolved yet, as no credential that reaches here can belong
  to one.
  """
  @spec put_site(t(), String.t()) :: {:ok, t()} | {:error, :site_not_found}
  def put_site(%__MODULE__{team_role: :guest}, _domain), do: {:error, :site_not_found}

  def put_site(%__MODULE__{team: team} = access, domain) when is_binary(domain) do
    case Sites.get_for_team(team, domain) do
      %Site{} = site -> {:ok, %{access | site: %{site | team: team}}}
      nil -> {:error, :site_not_found}
    end
  end

  @spec require_scope(t(), String.t()) :: :ok | {:error, :insufficient_scope}
  def require_scope(%__MODULE__{scopes: scopes}, scope) do
    if scope in scopes, do: :ok, else: {:error, :insufficient_scope}
  end

  @spec require_team_role(t(), [Teams.Membership.role()]) :: :ok | {:error, :insufficient_role}
  def require_team_role(%__MODULE__{team_role: role}, roles) do
    if role in roles, do: :ok, else: {:error, :insufficient_role}
  end

  @spec require_unlocked_team(t()) :: :ok | {:error, :team_locked}
  def require_unlocked_team(%__MODULE__{team: team}) do
    if Teams.locked?(team), do: {:error, :team_locked}, else: :ok
  end

  @spec require_site(t()) :: :ok | {:error, :site_not_found}
  def require_site(%__MODULE__{site: %Site{}}), do: :ok
  def require_site(%__MODULE__{}), do: {:error, :site_not_found}
end
