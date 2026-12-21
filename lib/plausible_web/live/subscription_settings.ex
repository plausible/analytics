defmodule PlausibleWeb.Live.SubscriptionSettings do
  @moduledoc """
  LiveView for the subscription settings page.
  """
  use PlausibleWeb, :live_view
  use Plausible

  require Plausible.Billing

  import PlausibleWeb.Components.Billing.Helpers

  alias Plausible.Teams

  def mount(_params, _session, socket) do
    team = socket.assigns.current_team

    if Teams.setup?(team) &&
         socket.assigns.current_team_role not in Plausible.Billing.allowed_roles() do
      {:ok, redirect(socket, to: ~p"/sites")}
    else
      subscription = Teams.Billing.get_subscription(team)
      invoices = Plausible.Billing.get_invoices(subscription)
      pageview_usage = Teams.Billing.monthly_pageview_usage(team)
      site_usage = Teams.Billing.site_usage(team)
      team_member_usage = Teams.Billing.team_member_usage(team)

      usage = %{
        monthly_pageviews: pageview_usage,
        sites: site_usage,
        team_members: team_member_usage
      }

      notification_type = Plausible.Billing.Quota.usage_notification_type(team, usage)

      total_pageview_usage_domain =
        if site_usage == 1 do
          [site] = Plausible.Teams.owned_sites(team)
          site.domain
        else
          on_ee(do: team && consolidated_view_domain(team), else: nil)
        end

      socket =
        socket
        |> assign(:subscription, subscription)
        |> assign(:invoices, invoices)
        |> assign(:pageview_limit, Teams.Billing.monthly_pageview_limit(subscription))
        |> assign(:pageview_usage, pageview_usage)
        |> assign(:site_usage, site_usage)
        |> assign(:site_limit, Teams.Billing.site_limit(team))
        |> assign(:team_member_limit, Teams.Billing.team_member_limit(team))
        |> assign(:team_member_usage, team_member_usage)
        |> assign(:notification_type, notification_type)
        |> assign(:total_pageview_usage_domain, total_pageview_usage_domain)
        |> assign_api_request_usage(team)

      {:ok, socket}
    end
  end

  on_ee do
    alias Phoenix.LiveView.AsyncResult

    def handle_event("select-api-request-hour", %{"index" => index}, socket) do
      %{hour: hour, count: count} =
        Enum.at(socket.assigns.api_request_usage.result.per_hour, String.to_integer(index))

      socket = assign(socket, :selected_api_request_hour, hour)

      {:noreply, if(count > 0, do: load_api_request_breakdown(socket), else: socket)}
    end

    def handle_event("load-api-request-breakdown", _params, socket) do
      {:noreply, load_api_request_breakdown(socket)}
    end

    defp assign_api_request_usage(socket, nil), do: assign(socket, :api_request_usage, nil)

    defp assign_api_request_usage(socket, team) do
      socket =
        assign(socket,
          selected_api_request_hour: nil,
          api_request_breakdown_hour: nil,
          api_request_breakdown: %AsyncResult{}
        )

      if connected?(socket) do
        assign_async(socket, :api_request_usage, fn ->
          {:ok,
           %{
             api_request_usage: %{
               limit: Teams.Billing.mcp_hourly_request_limit(team),
               per_hour: Plausible.ApiRequestLog.usage_by_hour(team)
             }
           }}
        end)
      else
        assign(socket, :api_request_usage, AsyncResult.loading())
      end
    end

    defp load_api_request_breakdown(socket) do
      %{
        current_team: team,
        api_request_usage: usage,
        selected_api_request_hour: selected_hour
      } = socket.assigns

      %{hour: hour} = selected_api_request_usage(usage.result.per_hour, selected_hour)

      case socket.assigns do
        %{api_request_breakdown_hour: ^hour, api_request_breakdown: %AsyncResult{failed: nil}} ->
          socket

        _ ->
          socket
          |> assign(:api_request_breakdown_hour, hour)
          |> assign_async(:api_request_breakdown, fn ->
            {:ok, %{api_request_breakdown: Teams.Billing.api_request_usage_breakdown(team, hour)}}
          end)
      end
    end
  else
    defp assign_api_request_usage(socket, _team), do: assign(socket, :api_request_usage, nil)
  end

  def render(assigns) do
    ~H"""
    <.settings_tiles>
      <%= if is_nil(@current_team) || Plausible.Teams.on_trial?(@current_team) do %>
        <.tile docs="trial-to-paid">
          <:title>Current plan</:title>
          <div class="flex flex-col sm:flex-row justify-between items-start sm:items-center gap-4">
            <div class="flex flex-col gap-1">
              <div class="flex items-center gap-2">
                <span class="text-sm font-semibold dark:text-gray-100">Free trial</span>
                <.pill :if={@current_team} color={:yellow}>
                  {Plausible.Teams.trial_days_left(@current_team)} days left
                </.pill>
              </div>
              <p
                :if={is_nil(@current_team)}
                class="text-sm text-gray-600 dark:text-gray-400"
              >
                Your 30-day trial will start when you add your first site
              </p>
            </div>
            <.button_link
              href={~p"/billing/choose-plan"}
              id="upgrade-or-change-plan-link"
            >
              {trial_button_label(@current_team)}
            </.button_link>
          </div>
        </.tile>
      <% else %>
        <.tile docs="billing">
          <:title>Current plan</:title>
          <%= if @subscription do %>
            <div class="flex flex-col gap-5">
              <PlausibleWeb.Components.Billing.Notice.subscription_cancelled
                subscription={@subscription}
                dismissable={false}
              />
              <div class="flex flex-col sm:flex-row justify-between items-start gap-4">
                <div class="flex flex-col gap-1">
                  <div class="flex items-center gap-2 flex-wrap">
                    <span class="text-sm font-semibold dark:text-gray-100">
                      {present_plan_name(Plausible.Billing.Plans.get_subscription_plan(@subscription))}
                    </span>
                    <.pill color={subscription_pill_color(@subscription.status)}>
                      {present_subscription_status(@subscription.status)}
                    </.pill>
                  </div>
                  <p class="text-sm text-gray-600 dark:text-gray-400">
                    Up to {PlausibleWeb.AuthView.subscription_quota(@subscription)} monthly pageviews
                  </p>
                  <%= cond do %>
                    <% Plausible.Billing.Subscription.manual_subscription?(@subscription) && @subscription.next_bill_date -> %>
                      <p class="text-sm text-gray-600 dark:text-gray-400">
                        Paid until {Calendar.strftime(@subscription.next_bill_date, "%b %-d, %Y")}
                      </p>
                    <% @subscription.next_bill_amount && @subscription.next_bill_date -> %>
                      <p class="text-sm text-gray-600 dark:text-gray-400">
                        {PlausibleWeb.BillingView.present_currency(@subscription.currency_code)}{@subscription.next_bill_amount} / {present_subscription_interval(
                          @subscription
                        )} • Renews on {Calendar.strftime(@subscription.next_bill_date, "%b %-d, %Y")}
                      </p>
                    <% true -> %>
                  <% end %>
                </div>
                <div class="flex gap-2">
                  <.button_link
                    :if={
                      Plausible.Billing.Subscriptions.resumable?(@subscription) &&
                        @subscription.update_url
                    }
                    theme="secondary"
                    href={@subscription.update_url}
                    id="billing-details-link"
                  >
                    Billing details
                  </.button_link>
                  <.button_link
                    :if={
                      not (Plausible.Teams.Billing.enterprise_configured?(@current_team) &&
                             Plausible.Billing.Subscriptions.halted?(@subscription))
                    }
                    href={~p"/billing/choose-plan"}
                    id="upgrade-or-change-plan-link"
                  >
                    {change_plan_button_label(@subscription)}
                  </.button_link>
                </div>
              </div>
            </div>
          <% else %>
            <PlausibleWeb.Components.Billing.Notice.usage_notification
              type={:trial_ended}
              team={@current_team}
            />
          <% end %>
        </.tile>
      <% end %>

      <.tile docs="subscription-plans">
        <:title>
          <a id="subscription">Pageview usage</a>
        </:title>

        <div class="flex flex-col gap-8">
          <PlausibleWeb.Components.Billing.Notice.usage_notification
            :if={
              @notification_type in [
                :pageview_approaching_limit,
                :traffic_exceeded_current_cycle,
                :traffic_exceeded_last_cycle,
                :traffic_exceeded_sustained,
                :grace_period_active,
                :manual_lock_grace_period_active,
                :dashboard_locked
              ]
            }
            type={@notification_type}
            team={@current_team}
          />
          <PlausibleWeb.Components.Billing.render_monthly_pageview_usage
            usage={@pageview_usage}
            limit={@pageview_limit}
            total_pageview_usage_domain={@total_pageview_usage_domain}
          />
        </div>
      </.tile>

      <.tile docs="subscription-plans">
        <:title>Site and team usage</:title>

        <div class="flex flex-col gap-8">
          <PlausibleWeb.Components.Billing.Notice.usage_notification
            :if={
              @notification_type in [
                :site_limit_reached,
                :team_member_limit_reached,
                :site_and_team_member_limit_reached
              ]
            }
            type={@notification_type}
            team={@current_team}
          />
          <div class="grid grid-cols-2 gap-8">
            <PlausibleWeb.Components.Billing.usage_item
              progress_bar_id="site-usage-row"
              usage={@site_usage}
              limit={@site_limit}
              value_test_id="sites-usage"
            >
              <:label>Owned sites</:label>
            </PlausibleWeb.Components.Billing.usage_item>
            <PlausibleWeb.Components.Billing.usage_item
              progress_bar_id="team-member-usage-row"
              usage={@team_member_usage}
              limit={@team_member_limit}
              value_test_id="team-member-usage"
            >
              <:label>Team members</:label>
            </PlausibleWeb.Components.Billing.usage_item>
          </div>
        </div>
      </.tile>

      <.tile :if={@api_request_usage} docs="data-access">
        <:title>API and MCP usage</:title>

        <.async_result :let={usage} assign={@api_request_usage}>
          <:loading>
            <div class="flex gap-2 items-center text-sm text-gray-500 dark:text-gray-400">
              <.spinner /> Loading API usage...
            </div>
          </:loading>
          <:failed>
            <p class="text-sm text-gray-500 dark:text-gray-400">
              API usage is not available right now.
            </p>
          </:failed>
          <PlausibleWeb.Components.Billing.api_request_usage_chart
            per_hour={usage.per_hour}
            limit={usage.limit}
            selected={selected_api_request_usage(usage.per_hour, @selected_api_request_hour)}
          >
            <PlausibleWeb.Components.Billing.api_request_usage_breakdown
              breakdown={@api_request_breakdown}
              on_toggle={JS.push("load-api-request-breakdown")}
            />
          </PlausibleWeb.Components.Billing.api_request_usage_chart>
        </.async_result>
      </.tile>

      <.tile :if={@subscription} docs="download-invoices">
        <:title>
          <a id="invoices">Invoices</a>
        </:title>
        <%= case @invoices do %>
          <% {:ok, []} -> %>
            <p class="mt-10 mb-12 text-center text-sm text-gray-600 dark:text-gray-400">
              You don't have any invoices yet.
            </p>
          <% {:error, :request_failed} -> %>
            <.notice theme={:gray} title="We couldn't retrieve your invoices">
              Please refresh the page or try again later
            </.notice>
          <% {:ok, invoice_list} when is_list(invoice_list) -> %>
            <div x-data="{showAll: false}" x-cloak>
              <.table
                rows={Enum.with_index(invoice_list)}
                row_attrs={
                  fn {_invoice, idx} ->
                    %{
                      "x-show" => "showAll || #{idx} < 3"
                    }
                  end
                }
              >
                <:tbody :let={{invoice, _idx}}>
                  <.td>{invoice.date}</.td>
                  <.td>{invoice.price}</.td>
                  <.td class="flex justify-end">
                    <.styled_link href={invoice_url(invoice)} new_tab={true}></.styled_link>
                  </.td>
                </:tbody>
                <tr :if={length(invoice_list) > 3}>
                  <td colspan="3">
                    <.button
                      theme="secondary"
                      x-on:click="showAll = true"
                      x-show="!showAll"
                      class="mt-6"
                    >
                      Show more
                    </.button>
                  </td>
                </tr>
              </.table>
            </div>
        <% end %>
      </.tile>
    </.settings_tiles>

    <%= if Plausible.Billing.Subscriptions.resumable?(@subscription) && @subscription.cancel_url do %>
      <div class="flex gap-2">
        <.button_link theme="danger" href={@subscription.cancel_url}>
          Cancel plan
        </.button_link>
        <%= if Application.get_env(:plausible, :environment) == "dev" do %>
          <.button_link
            href={@subscription.update_url}
            theme="secondary"
            class="text-yellow-600 dark:text-yellow-400"
          >
            [DEV ONLY] Change status
          </.button_link>
        <% end %>
      </div>
    <% end %>
    """
  end

  defp invoice_url(%{url: url}), do: url
  defp invoice_url(%{transaction_id: transaction_id}), do: ~p"/billing/invoice/#{transaction_id}"

  defp selected_api_request_usage(per_hour, nil), do: List.last(per_hour)
  defp selected_api_request_usage(per_hour, hour), do: Enum.find(per_hour, &(&1.hour == hour))

  on_ee do
    defp consolidated_view_domain(team) do
      view = Plausible.ConsolidatedView.get(team)

      if not is_nil(view) and Plausible.ConsolidatedView.ok_to_display?(team) do
        view.domain
      end
    end
  end
end
