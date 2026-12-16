defmodule Plausible.Auth.Access do
  @moduledoc """
  What a request's credential resolved to: the user, the granted scopes, the
  team they act in with their role there, and the site with their role on it.

  It's built in steps. The plug that authenticates the credential starts it
  with `new/4`. Then `put_team/2` or `put_site/3` resolve the team, depending
  on whether the operation is about a site. Each fact is loaded once, so
  operations check it instead of querying the same rows again. The team comes
  with its subscription, and the site shares that team.

  ## Which team

  A credential bound to a team (OAuth grants, team-scoped API keys) only acts
  in that team. A requested team is ignored, and a site must belong to the
  bound team.

  A credential bound to no team (legacy API keys) acts as its user:

    * with a site, in the site's team. Don't pass a requested team then.
    * without a site, in the requested team, if the user is a member. A
      missing, malformed or unknown team is ignored, leaving `team` `nil`.
      The operation decides what no team means.

  A guest role is kept as is. Operations decide whether it's enough.

  The `require_*` checks don't depend on the interface. They return a reason
  and each interface decides how to report it.
  """

  alias Plausible.{Site, Sites, Teams}

  @type t :: %__MODULE__{
          credential: struct(),
          user: Plausible.Auth.User.t(),
          scopes: [String.t()],
          credential_team_id: pos_integer() | nil,
          team: Teams.Team.t() | nil,
          team_role: Teams.Membership.role() | nil,
          site: Site.t() | nil,
          site_role: Teams.Membership.role() | nil
        }

  @enforce_keys [:credential, :user, :scopes, :credential_team_id]
  defstruct [
    :credential,
    :user,
    :scopes,
    :credential_team_id,
    team: nil,
    team_role: nil,
    site: nil,
    site_role: nil
  ]

  @doc """
  Starts access for an authenticated credential. `scopes` are all the scopes
  it may use, and `credential_team_id` the team it's bound to, if any.
  """
  @spec new(struct(), Plausible.Auth.User.t(), [String.t()], pos_integer() | nil) :: t()
  def new(credential, user, scopes, credential_team_id) do
    %__MODULE__{
      credential: credential,
      user: user,
      scopes: scopes,
      credential_team_id: credential_team_id
    }
  end

  @doc """
  Puts the team the request acts in, with the user's role there. See
  "Which team" for how `requested_team`, an id or identifier, is used.
  """
  @spec put_team(t(), pos_integer() | String.t() | nil) :: {:ok, t()} | {:error, :not_a_member}
  def put_team(access, requested_team \\ nil)

  def put_team(%__MODULE__{credential_team_id: nil} = access, requested_team) do
    case Teams.get_with_subscription_and_role(requested_team, access.user) do
      nil -> {:ok, access}
      team_and_role -> put_team_and_role(access, team_and_role)
    end
  end

  def put_team(%__MODULE__{credential_team_id: team_id} = access, _requested_team) do
    case Teams.get_with_subscription_and_role(team_id, access.user) do
      nil -> {:error, :not_a_member}
      team_and_role -> put_team_and_role(access, team_and_role)
    end
  end

  defp put_team_and_role(_access, {_team, nil}), do: {:error, :not_a_member}
  defp put_team_and_role(access, {team, role}), do: {:ok, %{access | team: team, team_role: role}}

  @doc """
  Puts the site with the current or previous `domain`, and its team. The user
  needs a role in that team, or a guest role on the site. The site must
  belong to the team already put, or else to the credential's team.

  Consolidated views are left out, unless `include_consolidated?: true`.
  """
  @spec put_site(t(), String.t(), include_consolidated?: boolean()) ::
          {:ok, t()} | {:error, :site_not_found}
  def put_site(%__MODULE__{} = access, domain, opts \\ []) when is_binary(domain) do
    with {site, team_role, guest_role} <- Sites.get_with_team_and_roles(domain, access.user, opts),
         true <- team_id(access) in [nil, site.team_id],
         role when not is_nil(role) <- site_role(team_role, guest_role) do
      {:ok, %{access | site: site, team: site.team, team_role: team_role, site_role: role}}
    else
      _ -> {:error, :site_not_found}
    end
  end

  defp team_id(%__MODULE__{team: %Teams.Team{id: id}}), do: id
  defp team_id(%__MODULE__{credential_team_id: id}), do: id

  defp site_role(:guest, guest_role), do: guest_role
  defp site_role(team_role, _guest_role), do: team_role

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
