defmodule Plausible.Sites.Operations.GetSite do
  @moduledoc """
  A site's domain, timezone, custom properties and tracker script
  configuration, which is created with defaults when missing.
  """

  alias Plausible.Teams.Membership

  use Plausible.Operation,
    name: "get_site",
    scope: Plausible.Auth.Scopes.sites_read(),
    site_scoped?: true,
    roles: [
      team: Membership.roles!([:owner, :admin, :editor, :viewer]),
      guest: [:editor, :viewer]
    ],
    input_schema: %{
      type: "object",
      properties: %{site_id: %{type: "string", description: "The domain of the site."}},
      required: ["site_id"],
      additionalProperties: false
    }

  @impl Plausible.Operation
  def call(context, _input) do
    site = context.site
    {:ok, config} = PlausibleWeb.Tracker.get_or_create_tracker_script_configuration(site)

    {:ok,
     %{
       domain: site.domain,
       timezone: site.timezone,
       custom_properties: site.allowed_event_props || [],
       tracker_script_configuration: config
     }}
  end
end
