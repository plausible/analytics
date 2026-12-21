defmodule Plausible.Auth.CredentialContext do
  @moduledoc """
  What a request's credential resolved to: the user, scopes, team and site,
  with the user's roles. Started by the authenticating plug with `new/4`, then
  completed by a `resolve_*` function.

  OAuth grants and team-scoped API keys act only in their team. Legacy API
  keys act as their user, either for a site or for the request's team.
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

  @spec new(struct(), Plausible.Auth.User.t(), [String.t()], pos_integer() | nil) :: t()
  def new(credential, user, scopes, credential_team_id) do
    %__MODULE__{
      credential: credential,
      user: user,
      scopes: scopes,
      credential_team_id: credential_team_id
    }
  end

  @spec resolve_credential_team(t()) :: {:ok, t()} | {:error, :not_a_member}
  def resolve_credential_team(%__MODULE__{credential_team_id: team_id} = credential_context)
      when is_integer(team_id) do
    case Teams.get_with_subscription_and_role(team_id, credential_context.user) do
      {team, role} when not is_nil(role) ->
        {:ok, %{credential_context | team: team, team_role: role}}

      _ ->
        {:error, :not_a_member}
    end
  end

  @doc """
  Ignores the request's team.
  """
  @spec resolve_legacy_credential_team_by_site(t(), String.t(), include_consolidated?: boolean()) ::
          {:ok, t()} | {:error, :site_not_found}
  def resolve_legacy_credential_team_by_site(
        %__MODULE__{credential_team_id: nil} = credential_context,
        domain,
        opts \\ []
      ) do
    with {site, team_role, guest_role} <-
           Sites.get_with_team_and_roles(domain, credential_context.user, opts),
         role when not is_nil(role) <- if(team_role == :guest, do: guest_role, else: team_role) do
      {:ok,
       %{credential_context | site: site, team: site.team, team_role: team_role, site_role: role}}
    else
      _ -> {:error, :site_not_found}
    end
  end

  @doc """
  Ignores the request's site. A missing, malformed or unknown team leaves
  `team` `nil`.
  """
  @spec resolve_legacy_credential_team_by_team_id(t(), pos_integer() | String.t() | nil) ::
          {:ok, t()} | {:error, :not_a_member}
  def resolve_legacy_credential_team_by_team_id(
        %__MODULE__{credential_team_id: nil} = credential_context,
        team_id
      ) do
    case Teams.get_with_subscription_and_role(team_id, credential_context.user) do
      nil -> {:ok, credential_context}
      {_team, nil} -> {:error, :not_a_member}
      {team, role} -> {:ok, %{credential_context | team: team, team_role: role}}
    end
  end

  @doc """
  Needs the team resolved first.
  """
  @spec put_site(t(), String.t(), include_consolidated?: boolean()) ::
          {:ok, t()} | {:error, :site_not_found}
  def put_site(%__MODULE__{team: %Teams.Team{} = team} = credential_context, domain, opts \\ []) do
    with %Site{} = site <- Sites.get_for_team(team, domain, opts),
         role when not is_nil(role) <- site_role(credential_context, site) do
      {:ok, %{credential_context | site: %{site | team: team}, site_role: role}}
    else
      _ -> {:error, :site_not_found}
    end
  end

  defp site_role(%__MODULE__{team_role: :guest, user: user}, site) do
    case Teams.Memberships.site_role(site, user) do
      {:ok, {:guest_member, role}} -> role
      _ -> nil
    end
  end

  defp site_role(%__MODULE__{team_role: team_role}, _site), do: team_role

  @spec require_scope(t(), String.t()) :: :ok | {:error, :insufficient_scope}
  def require_scope(%__MODULE__{scopes: scopes}, scope) do
    if scope in scopes, do: :ok, else: {:error, :insufficient_scope}
  end

  @spec require_team_role(t(), [Teams.Membership.role()]) :: :ok | {:error, :insufficient_role}
  def require_team_role(%__MODULE__{team_role: role}, roles) do
    if role in roles, do: :ok, else: {:error, :insufficient_role}
  end

  @doc """
  For a guest, checks their guest role on the site.
  """
  @spec require_site_role(t(), [Teams.Membership.role()]) :: :ok | {:error, :insufficient_role}
  def require_site_role(%__MODULE__{site_role: role}, roles) do
    if role in roles, do: :ok, else: {:error, :insufficient_role}
  end

  @spec require_unlocked_team(t()) :: :ok | {:error, :team_locked}
  def require_unlocked_team(%__MODULE__{team: team}) do
    if Teams.locked?(team), do: {:error, :team_locked}, else: :ok
  end

  @spec require_feature(t(), module()) :: :ok | {:error, :upgrade_required}
  def require_feature(%__MODULE__{team: team}, feature), do: feature.check_availability(team)

  @spec require_site(t()) :: :ok | {:error, :site_not_found}
  def require_site(%__MODULE__{site: %Site{}}), do: :ok
  def require_site(%__MODULE__{}), do: {:error, :site_not_found}
end
