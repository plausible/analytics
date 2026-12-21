defmodule PlausibleWeb.Api.ExternalSitesController do
  use PlausibleWeb, :controller
  use Plausible.Repo
  use PlausibleWeb.Plugs.ErrorHandler

  import Plausible.Pagination

  alias Plausible.Auth.CredentialContext
  alias Plausible.Billing.Feature
  alias Plausible.Operation.{LegacyListSites, ListSites}
  alias Plausible.Sites
  alias Plausible.Goal
  alias Plausible.Goals
  alias Plausible.Props
  alias Plausible.Teams
  alias PlausibleWeb.Api.{AuthErrors, RateLimit}
  alias PlausibleWeb.Api.Helpers, as: H

  @default_limit 100
  @maximum_limit 1000
  @pagination_opts [
    cursor_fields: [{:id, :desc}],
    limit: @default_limit,
    maximum_limit: @maximum_limit
  ]

  plug :check_maximum_limit when action in [:index, :guests_index, :teams_index, :goals_index]

  def index(conn, params) do
    credential_context = conn.assigns.credential_context

    with {:ok, credential_context} <- resolve_team(credential_context, params["team_id"]),
         operation = list_sites_operation(credential_context),
         :ok <- operation.authorize(credential_context),
         :ok <- require_unlocked_team_with_stats_api(credential_context),
         {:ok, result} <- operation.execute(credential_context, list_sites_input(params), []) do
      json(conn, result)
    else
      {:error, code, message} when is_binary(message) ->
        Plausible.OpenTelemetry.add_error_attribute(code)
        H.bad_request(conn, message)

      error ->
        refuse_list_sites(conn, error)
    end
  end

  defp list_sites_operation(%CredentialContext{team: nil}), do: LegacyListSites
  defp list_sites_operation(_credential_context), do: ListSites

  # `team_id` is resolved above, and query strings carry `limit` as a string.
  defp list_sites_input(params) do
    input = Map.take(params, ["after", "before", "limit"])

    with %{"limit" => limit} when is_binary(limit) <- input,
         {limit, ""} <- Integer.parse(limit) do
      %{input | "limit" => limit}
    else
      _ -> input
    end
  end

  # A legacy key has no team until it resolves, so a failed lookup charges the user.
  defp resolve_team(%CredentialContext{credential_team_id: nil} = context, team_id) do
    case CredentialContext.resolve_legacy_credential_team_by_team_id(context, team_id) do
      {:ok, context} ->
        with :ok <- RateLimit.check_burst_and_hourly(context.credential, context.team),
             do: {:ok, context}

      error ->
        with :ok <- RateLimit.check_burst(context.credential, nil), do: error
    end
  end

  defp resolve_team(context, _team_id) do
    with {:ok, context} <- CredentialContext.resolve_credential_team(context),
         :ok <- RateLimit.check_burst_and_hourly(context.credential, context.team),
         do: {:ok, context}
  end

  # Only the REST API refuses locked teams and checks the Stats API plan feature.
  defp require_unlocked_team_with_stats_api(%CredentialContext{team: nil}), do: :ok

  defp require_unlocked_team_with_stats_api(credential_context) do
    with :ok <- CredentialContext.require_unlocked_team(credential_context),
         do: CredentialContext.require_feature(credential_context, Feature.StatsAPI)
  end

  defp refuse_list_sites(conn, {:error, :team_locked}),
    do: refuse_list_sites(conn, {:error, :site_locked})

  defp refuse_list_sites(conn, {:error, reason})
       when reason in [:not_a_member, :insufficient_role],
       do: refuse_list_sites(conn, {:error, :invalid_api_key})

  defp refuse_list_sites(conn, error), do: AuthErrors.send_error(conn, ListSites.scope(), error)

  def guests_index(conn, params) do
    case find_site(conn, [:owner, :admin, :editor, :viewer]) do
      {:ok, site} ->
        opts = [
          cursor_fields: [sort_index: :asc],
          limit: @default_limit,
          maximum_limit: @maximum_limit
        ]

        page = site |> Sites.list_guests_query() |> paginate(params, opts)

        json(conn, %{
          guests:
            Enum.map(page.entries, fn entry ->
              Map.take(entry, [:email, :role, :status])
            end),
          meta: pagination_meta(page.metadata)
        })

      {:error, :site_not_found} ->
        H.not_found(conn, "Site could not be found")
    end
  end

  def teams_index(conn, params) do
    user = conn.assigns.current_user
    team = conn.assigns.current_team

    page =
      user
      |> Teams.Users.teams_query(identifier: team && team.identifier, order_by: :id_desc)
      |> paginate(params, @pagination_opts)

    json(conn, %{
      teams:
        Enum.map(page.entries, fn team ->
          api_available? =
            Plausible.Billing.Feature.StatsAPI.check_availability(team) == :ok

          %{
            id: team.identifier,
            name: Teams.name(team),
            api_available: api_available?
          }
        end),
      meta: pagination_meta(page.metadata)
    })
  end

  def goals_index(conn, params) do
    case find_site(conn, [:owner, :admin, :editor, :viewer]) do
      {:ok, site} ->
        page =
          site
          |> Plausible.Goals.for_site_query()
          |> paginate(params, @pagination_opts)

        json(conn, %{
          goals:
            Enum.map(page.entries, fn goal ->
              %{
                id: goal.id,
                display_name: goal.display_name,
                goal_type: Goal.type(goal),
                event_name: goal.event_name,
                page_path: goal.page_path,
                custom_props: goal.custom_props
              }
            end),
          meta: pagination_meta(page.metadata)
        })

      {:error, :site_not_found} ->
        H.not_found(conn, "Site could not be found")
    end
  end

  def create_site(conn, params) do
    user = conn.assigns.current_user
    team = conn.assigns.current_team || Teams.get(params["team_id"])

    case Repo.transact(fn ->
           with {:ok, %{site: site}} <- Sites.create(user, params, team),
                {:ok, tracker_script_configuration} <-
                  get_or_create_config(site, params["tracker_script_configuration"] || %{}) do
             {:ok,
              struct(site,
                tracker_script_configuration: tracker_script_configuration
              )}
           else
             # Translates Multi error format to Repo.transact error format
             {:error, step_id, output, context} ->
               {:error, {step_id, output, context}}

             # already in Repo.transact error format
             {:error, reason} ->
               {:error, reason}
           end
         end) do
      {:ok, site} ->
        json(conn, get_site_response(site))

      {:error, {_, {:over_limit, limit}, _}} ->
        conn
        |> put_status(402)
        |> json(%{
          error:
            "Your account has reached the limit of #{limit} sites. To unlock more sites, please upgrade your subscription."
        })

      {:error, {_, :permission_denied, _}} ->
        conn
        |> put_status(403)
        |> json(%{
          error: "You can't add sites to the selected team."
        })

      {:error, {_, :multiple_teams, _}} ->
        conn
        |> put_status(400)
        |> json(%{
          error: "You must select a team with 'team_id' parameter."
        })

      {:error, {:tracker_script_configuration_invalid, %Ecto.Changeset{} = changeset}} ->
        conn
        |> put_status(400)
        |> json(serialize_errors(changeset, "tracker_script_configuration."))

      {:error, {_, %Ecto.Changeset{} = changeset, _}} ->
        conn
        |> put_status(400)
        |> json(serialize_errors(changeset))
    end
  end

  def get_site(conn, _params) do
    with {:ok, site} <- find_site(conn, [:owner, :admin, :editor, :viewer]),
         {:ok, tracker_script_configuration} <- get_or_create_config(site, %{}) do
      site = struct(site, tracker_script_configuration: tracker_script_configuration)

      json(conn, get_site_response(site))
    else
      {:error, :site_not_found} ->
        H.not_found(conn, "Site could not be found")
    end
  end

  def delete_site(conn, _params) do
    case find_site(conn, [:owner]) do
      {:ok, site} ->
        {:ok, _} = Plausible.Site.Removal.run(site)
        json(conn, %{"deleted" => true})

      {:error, :site_not_found} ->
        H.not_found(conn, "Site could not be found")
    end
  end

  def update_site(conn, params) do
    with {:ok, params} <- validate_update_payload(params),
         {:ok, site} <- find_site(conn, [:owner, :admin, :editor]),
         {:ok, site} <- do_update_site(site, params) do
      json(conn, get_site_response(site))
    else
      {:error, :site_not_found} ->
        H.not_found(conn, "Site could not be found")

      {:error, :no_changes} ->
        H.bad_request(
          conn,
          "Payload must contain at least one of the parameters 'domain', 'tracker_script_configuration'"
        )

      {:error, {:domain_change_invalid, %Ecto.Changeset{} = changeset}} ->
        conn
        |> put_status(400)
        |> json(serialize_errors(changeset))

      {:error, {:tracker_script_configuration_invalid, %Ecto.Changeset{} = changeset}} ->
        conn
        |> put_status(400)
        |> json(serialize_errors(changeset, "tracker_script_configuration."))
    end
  end

  defp validate_update_payload(params) do
    params = params |> Map.take(["domain", "tracker_script_configuration"]) |> Map.drop([nil])

    if map_size(params) == 0 do
      {:error, :no_changes}
    else
      {:ok, params}
    end
  end

  defp do_update_site(site, params) do
    Repo.transact(fn ->
      with {:ok, site} <-
             if(params["domain"],
               do: change_domain(site, params["domain"]),
               else: {:ok, site}
             ),
           {:ok, tracker_script_configuration} <-
             if(params["tracker_script_configuration"],
               do: update_config(site, params["tracker_script_configuration"]),
               else: get_or_create_config(site, %{})
             ) do
        {:ok, struct(site, tracker_script_configuration: tracker_script_configuration)}
      end
    end)
  end

  defp change_domain(site, domain) do
    case Plausible.Site.Domain.change(site, domain) do
      {:ok, site} ->
        {:ok, site}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:error, {:domain_change_invalid, changeset}}
    end
  end

  def find_or_create_guest(conn, params) do
    with {:ok, email} <- expect_param_key(params, "email"),
         {:ok, role} <- expect_param_key(params, "role", ["viewer", "editor"]),
         {:ok, site} <- find_site(conn, [:owner, :admin]) do
      existing = Repo.one(Sites.list_guests_query(site, email: email))

      if existing do
        json(conn, %{
          role: existing.role,
          email: existing.email,
          status: existing.status
        })
      else
        case Teams.Invitations.InviteToSite.invite(
               site,
               conn.assigns.current_user,
               email,
               role
             ) do
          {:ok, invitation} ->
            json(conn, %{
              role: invitation.role,
              email: invitation.team_invitation.email,
              status: "invited"
            })
        end
      end
    else
      {:error, :site_not_found} ->
        H.not_found(conn, "Site could not be found")

      {:missing, "role"} ->
        H.bad_request(
          conn,
          "Parameter `role` is required to create guest. Possible values: `viewer` or `editor`"
        )

      {:missing, param} ->
        H.bad_request(conn, "Parameter `#{param}` is required to create guest")
    end
  end

  def delete_guest(conn, params) do
    with {:ok, email} <- expect_param_key(params, "email"),
         {:ok, site} <- find_site(conn, [:owner, :admin]) do
      existing = Repo.one(Sites.list_guests_query(site, email: email))

      case existing do
        %{status: "invited", id: id} ->
          with guest_invitation when not is_nil(guest_invitation) <-
                 Repo.get(Teams.GuestInvitation, id) do
            Teams.Invitations.remove_guest_invitation(guest_invitation)
          end

        %{status: "accepted", email: email} ->
          with %{} = user <- Repo.get_by(Plausible.Auth.User, email: email) do
            Teams.Memberships.remove(site, user)
          end

        _ ->
          :ignore
      end

      json(conn, %{"deleted" => true})
    else
      {:error, :site_not_found} ->
        H.not_found(conn, "Site could not be found")

      {:missing, param} ->
        H.bad_request(conn, "Parameter `#{param}` is required to delete a guest")
    end
  end

  def find_or_create_shared_link(conn, params) do
    with {:ok, link_name} <- expect_param_key(params, "name"),
         {:ok, site} <- find_site(conn, [:owner, :admin, :editor]) do
      shared_link = Repo.get_by(Plausible.Site.SharedLink, site_id: site.id, name: link_name)

      shared_link =
        case shared_link do
          nil -> Sites.create_shared_link(site, link_name)
          link -> {:ok, link}
        end

      case shared_link do
        {:ok, link} ->
          json(conn, %{
            name: link.name,
            url: Sites.shared_link_url(site, link)
          })

        {:error, %Ecto.Changeset{} = changeset} ->
          {msg, _} = changeset.errors[:name]
          H.bad_request(conn, msg)

        {:error, :upgrade_required} ->
          H.payment_required(conn, "Your current subscription plan does not include Shared Links")
      end
    else
      {:error, :site_not_found} ->
        H.not_found(conn, "Site could not be found")

      {:missing, "name"} ->
        H.bad_request(conn, "Parameter `name` is required to create a shared link")

      e ->
        H.bad_request(conn, "Something went wrong: #{inspect(e)}")
    end
  end

  def find_or_create_goal(conn, params) do
    with {:ok, _} <- expect_param_key(params, "goal_type"),
         {:ok, site} <- find_site(conn, [:owner, :admin, :editor]),
         {:ok, goal} <- Goals.find_or_create(site, params) do
      json(conn, goal)
    else
      {:error, :site_not_found} ->
        H.not_found(conn, "Site could not be found")

      {:missing, param} ->
        H.bad_request(conn, "Parameter `#{param}` is required to create a goal")

      {:error, %Ecto.Changeset{} = changeset} ->
        message = Enum.map_join(changeset.errors, ", ", &translate_error/1)

        H.bad_request(conn, message)

      {:error, :upgrade_required} ->
        H.payment_required(
          conn,
          "Your current subscription plan does not include Custom Properties"
        )

      e ->
        H.bad_request(conn, "Something went wrong: #{inspect(e)}")
    end
  end

  def delete_goal(conn, params) do
    with {:ok, goal_id} <- expect_param_key(params, "goal_id"),
         {:ok, site} <- find_site(conn, [:owner, :admin, :editor]),
         :ok <- Goals.delete(goal_id, site) do
      json(conn, %{"deleted" => true})
    else
      {:error, :site_not_found} ->
        H.not_found(conn, "Site could not be found")

      {:error, :not_found} ->
        H.not_found(conn, "Goal could not be found")

      {:missing, "goal_id"} ->
        H.bad_request(conn, "Parameter `goal_id` is required to delete a goal")

      e ->
        H.bad_request(conn, "Something went wrong: #{inspect(e)}")
    end
  end

  def custom_props_index(conn, _params) do
    case find_site(conn, [:owner, :admin, :editor, :viewer]) do
      {:ok, site} ->
        properties =
          (site.allowed_event_props || [])
          |> Enum.sort()
          |> Enum.map(fn prop -> %{property: prop} end)

        json(conn, %{custom_properties: properties})

      {:error, :site_not_found} ->
        H.not_found(conn, "Site could not be found")
    end
  end

  def add_custom_prop(conn, params) do
    with {:ok, property} <- expect_param_key(params, "property"),
         {:ok, site} <- find_site(conn, [:owner, :admin, :editor]),
         {:ok, _} <- Props.allow(site, property) do
      json(conn, %{"created" => true})
    else
      {:error, :site_not_found} ->
        H.not_found(conn, "Site could not be found")

      {:missing, param} ->
        H.bad_request(conn, "Parameter `#{param}` is required to create a custom property")

      {:error, :upgrade_required} ->
        H.payment_required(
          conn,
          "Your current subscription plan does not include Custom Properties"
        )

      {:error, changeset} ->
        %{allowed_event_props: [error | _]} =
          Ecto.Changeset.traverse_errors(changeset, fn {_msg, opts} ->
            cond do
              opts[:type] == :list and opts[:validation] == :length ->
                "Can't add any more custom properties"

              opts[:type] == :string and opts[:validation] == :length ->
                "Parameter `property` is too long"

              true ->
                "Parameter `property` is invalid"
            end
          end)

        H.bad_request(conn, error)
    end
  end

  def delete_custom_prop(conn, params) do
    with {:ok, property} <- expect_param_key(params, "property"),
         # Property name is extracted from route URL via wildcard,
         # which returns a list.
         property = Path.join(property),
         {:ok, site} <- find_site(conn, [:owner, :admin, :editor]),
         {:ok, _} <- Props.disallow(site, property) do
      json(conn, %{"deleted" => true})
    else
      {:error, :site_not_found} ->
        H.not_found(conn, "Site could not be found")

      {:missing, param} ->
        H.bad_request(conn, "Parameter `#{param}` is required to delete a custom property")

      e ->
        H.bad_request(conn, "Something went wrong: #{inspect(e)}")
    end
  end

  defp check_maximum_limit(%{params: %{"limit" => limit}} = conn, _opts) when is_binary(limit) do
    case Integer.parse(limit) do
      {limit, ""} when limit > @maximum_limit ->
        H.bad_request(conn, "The maximum value of the 'limit' parameter is #{@maximum_limit}.")

      _ ->
        conn
    end
  end

  defp check_maximum_limit(conn, _opts), do: conn

  defp pagination_meta(meta) do
    %{
      after: meta.after,
      before: meta.before,
      limit: meta.limit
    }
  end

  defp find_site(conn, roles) do
    team = conn.assigns.current_team

    with %Plausible.Site{} = site <- conn.assigns[:site],
         true <- is_nil(team) or team.id == site.team_id,
         {:ok, {_, role}} <- Teams.Memberships.site_role(site, conn.assigns.current_user),
         true <- role in roles do
      {:ok, site}
    else
      _ -> {:error, :site_not_found}
    end
  end

  defp serialize_errors(changeset, field_prefix \\ "") do
    {field, {msg, _opts}} = List.first(changeset.errors)
    error_msg = field_prefix <> Atom.to_string(field) <> ": " <> msg
    %{"error" => error_msg}
  end

  defp expect_param_key(params, key, inclusion \\ [])

  defp expect_param_key(params, key, []) do
    case Map.fetch(params, key) do
      :error -> {:missing, key}
      res -> res
    end
  end

  defp expect_param_key(params, key, inclusion) do
    case expect_param_key(params, key, []) do
      {:ok, value} = ok ->
        if value in inclusion, do: ok, else: {:missing, key}

      _ ->
        {:missing, key}
    end
  end

  defp get_or_create_config(site, params) do
    case PlausibleWeb.Tracker.get_or_create_tracker_script_configuration(site, params) do
      {:ok, tracker_script_configuration} ->
        {:ok, tracker_script_configuration}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:error, {:tracker_script_configuration_invalid, changeset}}
    end
  end

  defp update_config(site, params) do
    case PlausibleWeb.Tracker.update_script_configuration(site, params, :installation) do
      {:ok, tracker_script_configuration} ->
        {:ok, tracker_script_configuration}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:error, {:tracker_script_configuration_invalid, changeset}}
    end
  end

  defp get_site_response(site) do
    site
    |> Map.take([:domain, :timezone, :tracker_script_configuration])
    # remap to `custom_properties`
    |> Map.put(:custom_properties, site.allowed_event_props || [])
  end

  defp translate_error({field, {msg, opts}}) do
    Enum.reduce(opts, "#{field}: #{msg}", fn {key, value}, acc ->
      String.replace(acc, "%{#{key}}", fn _ -> to_string(value) end)
    end)
  end
end
