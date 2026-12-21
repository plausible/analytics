defmodule PlausibleWeb.MCP.Tools.ListSites do
  @moduledoc false
  @behaviour PlausibleWeb.MCP.Tool

  alias Plausible.Auth.CredentialContext
  alias Plausible.Operation.ListSites
  alias Plausible.Stats.JSONSchema.Utils

  @definition %{
    name: "list_sites",
    title: "List sites",
    description:
      "List the sites (websites) the authorized team has access to. Returns each site's domain and timezone. " <>
        "The list is paginated: to get the next page, pass `meta.after` from the result as `after`.",
    inputSchema: Utils.to_draft_2020_12(ListSites.input_schema()),
    annotations: %{readOnlyHint: true}
  }

  @impl true
  def definition, do: @definition

  @impl true
  def operation, do: ListSites

  @impl true
  def call(%{assigns: %{credential_context: %CredentialContext{} = context}}, arguments),
    do: ListSites.execute(context, arguments, [])
end
