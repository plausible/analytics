defmodule PlausibleWeb.CustomerSupport.Team.Components.Billing do
  @moduledoc """
  Team billing component - handles subscription and custom plans
  """
  use PlausibleWeb, :live_component
  import PlausibleWeb.CustomerSupport.Live

  alias Plausible.Billing.EnterprisePlan
  alias Plausible.Billing.PaddleBilling
  alias Plausible.Billing.Plans
  alias Plausible.Teams
  import Ecto.Query, only: [from: 2]
  import PlausibleWeb.Components.Generic

  def update(%{team: team}, socket) do
    usage = Teams.Billing.quota_usage(team, with_features: true)

    limits = %{
      monthly_pageviews: Teams.Billing.monthly_pageview_limit(team),
      sites: Teams.Billing.site_limit(team),
      team_members: Teams.Billing.team_member_limit(team)
    }

    plans = get_plans(team.id)
    plan = Plans.get_subscription_plan(team.subscription)

    attrs = get_plan_attrs(plan)
    plan_form = to_form(EnterprisePlan.create_changeset(%EnterprisePlan{}, attrs))

    billing_subscriptions? = Teams.Billing.billing_subscriptions?(team)

    paddle_billing_import_pending? =
      billing_subscriptions? and Teams.Billing.new_subscription_type(team) == :classic

    {:ok,
     assign(socket,
       team: team,
       usage: usage,
       limits: limits,
       plan: plan,
       plans: plans,
       plan_form: plan_form,
       billing_subscription?: billing_subscriptions?,
       paddle_billing_import_pending?: paddle_billing_import_pending?,
       price_form: price_form(),
       show_plan_form?: false,
       editing_plan: nil,
       cost_estimate: 0
     )}
  end

  def render(assigns) do
    ~H"""
    <div>
      <script type="text/javascript">
        const featureChangeCallback = function(e) {
          const value = e.target.value
          const checked = e.target.checked
          const form = e.target.closest('form')

          if (value === 'sites_api' && checked) {
            form.querySelector('input[value=stats_api]').checked = true
          } else if (value === 'stats_api' && !checked) {
            form.querySelector('input[value=sites_api]').checked = false
          }
        }
      </script>

      <.notice
        :if={@paddle_billing_import_pending?}
        theme={:yellow}
        title="Subscription not in Paddle Billing yet"
        class="mt-6"
      >
        This team still has a Paddle Classic subscription, which will be imported to Paddle Billing.
        Plans can't be added or changed until the import is done, or until the subscription is cancelled.
      </.notice>

      <div class="flex">
        <.button
          :if={!@show_plan_form? and !@paddle_billing_import_pending?}
          id="new-custom-plan"
          phx-click="show-plan-form"
          phx-target={@myself}
          class="ml-auto mt-6"
        >
          New Custom Plan
        </.button>
      </div>

      <div class="mt-4 mb-4 text-gray-900 dark:text-gray-400">
        <.title :if={@team.subscription} class="mb-2">Subscription</.title>
        <.table :if={@team.subscription} rows={[@team.subscription]}>
          <:thead>
            <.th>Last bill date</.th>
            <.th>Next bill date</.th>
          </:thead>
          <:tbody :let={subscription}>
            <.td data-test-id="last-bill-date">{format_bill_date(subscription.last_bill_date)}</.td>
            <.td data-test-id="next-bill-date">{format_bill_date(subscription.next_bill_date)}</.td>
          </:tbody>
        </.table>

        <.title class="mt-8 mb-2">Usage</.title>
        <.table rows={monthly_pageviews_usage(@usage.monthly_pageviews, @limits.monthly_pageviews)}>
          <:thead>
            <.th invisible>Cycle</.th>
            <.th invisible>Dates</.th>
            <.th>Total</.th>
            <.th>Limit</.th>
          </:thead>
          <:tbody :let={{cycle, date, total, limit}}>
            <.td>{cycle}</.td>
            <.td>{date}</.td>
            <.td>
              <span class={if total > limit, do: "text-red-600"}>
                {number_format(total)}
              </span>
            </.td>
            <.td>{number_format(limit)}</.td>
          </:tbody>
        </.table>

        <%= if @usage.features != [] do %>
          <.title class="mt-8 mb-2">Features Used</.title>
          <span class="text-sm">
            {@usage.features |> Enum.map(& &1.display_name()) |> Enum.join(", ")}
          </span>
        <% end %>

        <.title :if={!@show_plan_form? and @plans != []} class="mt-8 mb-2">Custom Plans</.title>
        <.table :if={!@show_plan_form?} rows={@plans}>
          <:thead>
            <.th invisible>Interval</.th>
            <.th>Paddle Plan ID</.th>
            <.th>Limits</.th>
            <.th>Features</.th>
            <.th invisible>Actions</.th>
          </:thead>
          <:tbody :let={plan}>
            <.td class="align-top">
              {plan.billing_interval}
            </.td>
            <.td class="align-top" data-test-id={"plan-entry-#{plan.paddle_plan_id}"}>
              {plan.paddle_plan_id}
              <p :if={@billing_subscription? && plan.billing_product_id}>
                <.styled_link new_tab={true} href={paddle_product_url(plan)}>
                  <code>{plan.billing_product_id}</code>
                </.styled_link>
              </p>

              <p :if={@billing_subscription? && plan.billing_price_id}>
                <code>{plan.billing_price_id}</code>
              </p>

              <br :if={not @billing_subscription?} />

              <.button
                :if={not current_plan?(@team, plan)}
                id={"manual-subscribe-#{plan.paddle_plan_id}"}
                theme="secondary"
                size="sm"
                data-confirm={manual_subscribe_confirmation()}
                phx-click="manual-subscribe"
                phx-value-id={plan.id}
                phx-target={@myself}
              >
                Manual Subscribe
              </.button>

              <span
                :if={current_plan?(@team, plan)}
                class="inline-flex items-center px-2 py-0.5 rounded text-xs font-xs bg-red-100 text-red-800"
              >
                CURRENT
              </span>
              <span
                :if={
                  current_plan?(@team, plan) and
                    Plausible.Billing.Subscription.manual_subscription?(@team.subscription)
                }
                class="inline-flex items-center px-2 py-0.5 rounded text-xs font-xs bg-green-100 text-green-800"
              >
                MANUAL SUBSCRIPTION
              </span>
              <div class="mt-4">
              <.button
                :if={current_plan?(@team, plan) and manual_classic_subscription?(@team.subscription)}
                id="extend-manual-subscription"
                theme="secondary"
                size="xs"
                data-confirm={extend_manual_subscription_confirmation(@team.subscription)}
                phx-click="extend-manual-subscription"
                phx-target={@myself}
              >
                Extend by 1 year
              </.button>
            </div>
            </.td>
            <.td max_width="max-w-40">
              <.table rows={[
                {"Pageviews", number_format(plan.monthly_pageview_limit)},
                {"Sites", number_format(plan.site_limit)},
                {"Members", number_format(plan.team_member_limit)},
                {"API Requests", number_format(plan.hourly_api_request_limit)}
              ]}>
                <:tbody :let={{label, value}}>
                  <.td>{label}</.td>
                  <.td>{value}</.td>
                </:tbody>
              </.table>
            </.td>
            <.td class="align-top">
              <span :for={feat <- plan.features}>{feat.display_name()}<br /></span>
            </.td>
            <.td class="align-top">
              <.edit_button
                :if={!@paddle_billing_import_pending?}
                phx-click="edit-plan"
                phx-value-id={plan.id}
                phx-target={@myself}
              />
              <.delete_button
                :if={not current_plan?(@team, plan)}
                data-test-id={"delete-plan-#{plan.paddle_plan_id}"}
                data-confirm="Are you sure you want to delete this plan?"
                phx-click="delete-plan"
                phx-value-id={plan.id}
                phx-target={@myself}
              />
            </.td>
          </:tbody>
        </.table>

        <.form
          :let={f}
          :if={@show_plan_form?}
          for={@plan_form}
          id="save-plan"
          phx-submit={if @editing_plan, do: "update-plan", else: "save-plan"}
          phx-target={@myself}
          phx-change="estimate-cost"
        >
          <div class="flex flex-col gap-6 mt-6">
            <.plan_notice
              billing_subscription?={@billing_subscription?}
              editing_plan={@editing_plan}
            />
            <.input
              :if={@editing_plan || not @billing_subscription?}
              field={f[:paddle_plan_id]}
              label="Paddle Classic Plan ID"
              autocomplete="off"
              readonly={not is_nil(@editing_plan)}
            />
            <.input
              :if={@editing_plan && @billing_subscription?}
              field={f[:billing_product_id]}
              label="Paddle Billing Product ID"
              autocomplete="off"
              readonly
            />
            <.input
              :if={@editing_plan && @billing_subscription?}
              field={f[:billing_price_id]}
              label="Paddle Billing Price ID"
              autocomplete="off"
              readonly
            />
            <div
              :if={paddle_billing_plan?(@editing_plan, @billing_subscription?)}
              class="flex items-center gap-x-4"
            >
              <.input
                field={@price_form[:amount]}
                label="Price"
                autocomplete="off"
                width="w-[500]"
              />
              <.input
                type="select"
                options={["EUR", "USD", "GBP"]}
                field={@price_form[:currency]}
                label="Currency"
              />
            </div>
            <.input
              type="select"
              options={["monthly", "yearly"]}
              field={f[:billing_interval]}
              label="Billing Interval"
              autocomplete="off"
            />

            <div class="flex items-center gap-x-4">
              <.input
                field={f[:monthly_pageview_limit]}
                label="Monthly Pageview Limit"
                autocomplete="off"
                width="w-[500]"
              />
              <.preview for={f[:monthly_pageview_limit]} />
            </div>

            <div class="flex items-center gap-x-4">
              <.input width="w-[500]" field={f[:site_limit]} label="Site Limit" autocomplete="off" />
              <.preview for={f[:site_limit]} />
            </div>

            <div class="flex items-center gap-x-4">
              <.input
                field={f[:team_member_limit]}
                label="Team Member Limit"
                autocomplete="off"
                width="w-[500]"
              />
              <.preview for={f[:team_member_limit]} />
            </div>

            <div class="flex items-center gap-x-4">
              <.input
                field={f[:hourly_api_request_limit]}
                label="Hourly API Request Limit"
                autocomplete="off"
                width="w-[500]"
              />
              <.preview for={f[:hourly_api_request_limit]} />
            </div>
          </div>

          <div class="flex flex-col gap-2 mt-2">
            <.input
              :for={
                mod <-
                  Plausible.Billing.Feature.list()
                  |> Enum.sort_by(fn item -> if item.name() == :stats_api, do: 0, else: 1 end)
              }
              :if={mod not in Teams.Billing.free_features()}
              x-on:change="featureChangeCallback(event)"
              type="checkbox"
              value={mod in (f.source.changes[:features] || f.source.data.features || [])}
              name={"#{f.name}[features[]][#{mod.name()}]"}
              label={mod.display_name()}
            />
          </div>

          <div class="mt-10 flex align-center gap-x-4">
            <.input
              type="checkbox"
              field={f[:managed_proxy_price_modifier]}
              label="Managed proxy"
            />
          </div>

          <div class="mt-8 flex align-center gap-x-4">
            <.input_with_clipboard
              id="cost-estimate"
              name="cost-estimate"
              label={"#{(f[:billing_interval].value || "monthly")} cost estimate"}
              value={@cost_estimate}
            />

            <.button theme="secondary" phx-click="hide-plan-form" phx-target={@myself} class="mt-6">
              Cancel
            </.button>

            <.button type="submit" class="mt-6">
              {if @editing_plan, do: "Update Plan", else: "Save Custom Plan"}
            </.button>
          </div>
        </.form>
      </div>
    </div>
    """
  end

  def handle_event("show-plan-form", _, socket) do
    if Plausible.Billing.Subscription.manual_subscription?(socket.assigns.team.subscription) do
      failure(
        "Creating a new plan is prohibited due to a manual subscription. Edit the existing enterprise plan instead."
      )

      {:noreply, socket}
    else
      {:noreply,
       assign(socket, show_plan_form?: true, editing_plan: nil, price_form: price_form())}
    end
  end

  def handle_event("extend-manual-subscription", _, socket) do
    team = socket.assigns.team

    case Plausible.Billing.extend_manual_subscription(team) do
      {:ok, team} ->
        navigate_with_success(
          ~p"/cs/teams/team/#{team.id}?tab=billing",
          "Subscription extended until #{format_bill_date(team.subscription.next_bill_date)}"
        )

        {:noreply, socket}

      {:error, :not_manual} ->
        failure("Only a manual subscription can be extended")
        {:noreply, socket}
    end
  end

  def handle_event("manual-subscribe", %{"id" => plan_id}, socket) do
    %{team: team, plans: plans} = socket.assigns
    plan = Enum.find(plans, &(&1.id == String.to_integer(plan_id)))

    if plan && not current_plan?(team, plan) do
      case Plausible.Billing.create_manual_subscription(team, plan) do
        {:ok, _team} ->
          # Reload the whole page, so that e.g. the subscription status in the header updates too
          navigate_with_success(
            ~p"/cs/teams/team/#{team.id}?tab=billing",
            "Subscription created (manual)"
          )

          {:noreply, socket}

        {:error, :already_manual} ->
          failure("A team can only have one manual subscription")
          {:noreply, socket}

        {:error, :active_subscription} ->
          failure("The team has an active Paddle subscription. Cancel it in Paddle first.")
          {:noreply, socket}

        {:error, :not_latest_plan} ->
          failure("Only the latest enterprise plan can get a manual subscription")
          {:noreply, socket}

        {:error, :not_yearly} ->
          failure(
            "Manual subscriptions are only possible for yearly plans. Change the plan's billing interval to yearly first."
          )

          {:noreply, socket}

        {:error, changeset} ->
          failure("Error saving subscription: #{inspect(changeset.errors)}")
          {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("edit-plan", %{"id" => plan_id}, socket) do
    {plan_id, _} = Integer.parse(plan_id)
    plan = Enum.find(socket.assigns.plans, &(&1.id == plan_id))

    if plan do
      plan_form = to_form(EnterprisePlan.update_changeset(plan))

      {:noreply,
       assign(socket,
         show_plan_form?: true,
         editing_plan: plan,
         plan_form: plan_form,
         price_form: current_price_form(plan, socket.assigns.billing_subscription?)
       )}
    else
      {:noreply, socket}
    end
  end

  def handle_event("delete-plan", %{"id" => plan_id}, socket) do
    plan = Plausible.Repo.get(EnterprisePlan, plan_id)

    if not current_plan?(socket.assigns.team, plan),
      do: Plausible.Repo.delete(plan)

    plans = get_plans(socket.assigns.team.id)
    {:noreply, assign(socket, plans: plans)}
  end

  def handle_event("hide-plan-form", _, socket) do
    {:noreply, assign(socket, show_plan_form?: false, editing_plan: nil)}
  end

  def handle_event("estimate-cost", %{"enterprise_plan" => params} = all_params, socket) do
    socket = assign(socket, price_form: price_form(all_params["price"]))
    params = update_features_to_list(params)

    form = to_form(EnterprisePlan.create_changeset(%EnterprisePlan{}, params))

    params = sanitize_params(params)

    cost_estimate =
      Plausible.CustomerSupport.EnterprisePlan.estimate(
        billing_interval: params["billing_interval"],
        pageviews_per_month: get_int_param(params, "monthly_pageview_limit"),
        sites_limit: get_int_param(params, "site_limit"),
        team_members_limit: get_int_param(params, "team_member_limit"),
        api_calls_limit: get_int_param(params, "hourly_api_request_limit"),
        features: params["features"],
        managed_proxy_price_modifier: params["managed_proxy_price_modifier"] == "true"
      )

    {:noreply, assign(socket, cost_estimate: cost_estimate, plan_form: form)}
  end

  def handle_event("save-plan", %{"enterprise_plan" => params} = all_params, socket) do
    params = params |> update_features_to_list() |> sanitize_params()
    socket = assign(socket, price_form: price_form(all_params["price"]))

    case create_plan(socket.assigns, params, all_params["price"]) do
      {:ok, plan} ->
        success("Plan saved")
        plans = get_plans(socket.assigns.team.id)

        {:noreply,
         assign(socket,
           plans: plans,
           plan_form: to_form(EnterprisePlan.update_changeset(plan)),
           show_plan_form?: false,
           editing_plan: nil
         )}

      {:error, error} ->
        {:noreply, handle_plan_error(socket, "Error saving plan", error)}
    end
  end

  def handle_event("update-plan", %{"enterprise_plan" => params} = all_params, socket) do
    params = params |> update_features_to_list() |> sanitize_params()
    socket = assign(socket, price_form: price_form(all_params["price"]))

    case update_plan(socket.assigns, params, all_params["price"]) do
      {:ok, plan} ->
        success("Plan updated")
        plans = get_plans(socket.assigns.team.id)

        {:noreply,
         assign(socket,
           plans: plans,
           plan_form: to_form(EnterprisePlan.update_changeset(plan)),
           show_plan_form?: false,
           editing_plan: nil
         )}

      {:error, error} ->
        {:noreply, handle_plan_error(socket, "Error updating plan", error)}
    end
  end

  attr :billing_subscription?, :boolean, required: true
  attr :editing_plan, :any, required: true

  defp plan_notice(assigns) do
    assigns =
      assign(assigns,
        kind: plan_kind(assigns.billing_subscription?, assigns.editing_plan),
        new?: is_nil(assigns.editing_plan)
      )

    ~H"""
    <.notice :if={@kind == :billing} theme={:yellow} title="Paddle Billing plan">
      <%= if @new? do %>
        Saving creates a product and a price in Paddle Billing and links them to this plan.
      <% else %>
        Saving updates the product in Paddle Billing.
        If the price, the currency or the billing interval changes, a new price replaces the old one.
        Current subscribers pay the old price until they change their plan.
      <% end %>
    </.notice>
    <.notice :if={@kind == :classic} theme={:yellow} title="Paddle Classic plan">
      <%= if @new? do %>
        Create the plan in Paddle Classic first and enter its ID below.
        Saving stores the plan in Plausible only. Nothing is sent to Paddle.
      <% else %>
        Saving changes the plan in Plausible only. Nothing is sent to Paddle.
      <% end %>
    </.notice>
    """
  end

  defp plan_kind(billing_subscription?, plan) do
    if paddle_billing_plan?(plan, billing_subscription?), do: :billing, else: :classic
  end

  # Helper functions
  defp paddle_product_url(plan) do
    PaddleBilling.Api.vendors_domain() <> "/products-v2/" <> plan.billing_product_id
  end

  defp create_plan(%{team: team} = assigns, params, price_params) do
    if assigns.billing_subscription? do
      with {:ok, price} <- parse_price(price_params) do
        PaddleBilling.EnterprisePlans.create(team, params, price)
      end
    else
      %EnterprisePlan{team_id: team.id}
      |> EnterprisePlan.create_changeset(params)
      |> Plausible.Repo.insert()
    end
  end

  defp paddle_billing_plan?(_plan, false = _billing_subscription?), do: false
  defp paddle_billing_plan?(nil, true), do: true
  defp paddle_billing_plan?(plan, true), do: not is_nil(plan.billing_price_id)

  defp update_plan(%{team: team, editing_plan: plan} = assigns, params, price_params) do
    Plausible.Repo.transact(fn ->
      with {:ok, plan} <- do_update_plan(assigns, plan, params, price_params) do
        maybe_sync_team_api_limit(team, plan)
        {:ok, plan}
      end
    end)
  end

  defp do_update_plan(assigns, plan, params, price_params) do
    if paddle_billing_plan?(plan, assigns.billing_subscription?) do
      with {:ok, price} <- parse_price(price_params) do
        PaddleBilling.EnterprisePlans.update(plan, params, price)
      end
    else
      plan
      |> EnterprisePlan.update_changeset(params)
      |> Plausible.Repo.update()
    end
  end

  defp handle_plan_error(socket, message, %Ecto.Changeset{} = changeset) do
    failure("#{message}: #{inspect(changeset.errors)}")
    assign(socket, plan_form: to_form(changeset))
  end

  defp handle_plan_error(socket, _message, :invalid_price) do
    failure("Price must be a positive amount with at most two decimal places")
    socket
  end

  defp handle_plan_error(socket, message, reason) do
    failure("#{message} in Paddle Billing: #{inspect(reason)}")
    socket
  end

  defp price_form(params \\ %{"amount" => "", "currency" => "EUR"}) do
    to_form(params || %{}, as: :price)
  end

  defp current_price_form(%EnterprisePlan{billing_price_id: price_id} = plan, true)
       when is_binary(price_id) do
    case PaddleBilling.EnterprisePlans.current_price(plan) do
      {:ok, price} ->
        price_form(%{
          "amount" => price |> Money.to_decimal() |> Decimal.to_string(:normal),
          "currency" => to_string(Money.to_currency_code(price))
        })

      {:error, reason} ->
        failure("Couldn't load the price from Paddle Billing: #{inspect(reason)}")
        price_form()
    end
  end

  defp current_price_form(_plan, _billing_subscription?), do: price_form()

  defp parse_price(%{"amount" => amount, "currency" => currency})
       when currency in ["EUR", "USD", "GBP"] do
    case Decimal.parse(String.trim(amount)) do
      {decimal, ""} ->
        if Decimal.gt?(decimal, 0) and Decimal.scale(decimal) <= 2 do
          {:ok, Money.new(currency, decimal)}
        else
          {:error, :invalid_price}
        end

      _ ->
        {:error, :invalid_price}
    end
  end

  defp parse_price(_price_params), do: {:error, :invalid_price}

  defp maybe_sync_team_api_limit(%{subscription: nil}, _plan), do: :ok

  defp maybe_sync_team_api_limit(team, %EnterprisePlan{id: plan_id} = plan) do
    case Plans.get_enterprise_plan(team.subscription) do
      %EnterprisePlan{id: ^plan_id} ->
        Plausible.Repo.update_all(
          from(t in Teams.Team, where: t.id == ^team.id),
          set: [hourly_api_request_limit: plan.hourly_api_request_limit]
        )

      _ ->
        :ok
    end

    :ok
  end

  defp get_plan_attrs(plan) when is_map(plan) do
    Map.take(plan, [
      :billing_interval,
      :monthly_pageview_limit,
      :site_limit,
      :team_member_limit,
      :hourly_api_request_limit,
      :features
    ])
    |> Map.update(:features, [], fn features ->
      Enum.map(features, &to_string(&1.name()))
    end)
  end

  defp get_plan_attrs(_) do
    %{
      monthly_pageview_limit: 10_000,
      hourly_api_request_limit: 600,
      site_limit: 10,
      team_member_limit: 10,
      features: Plausible.Billing.Feature.list() -- [Plausible.Billing.Feature.SSO]
    }
  end

  defp monthly_pageviews_usage(usage, limit) do
    usage
    |> Enum.sort_by(fn {_cycle, usage} -> usage.date_range.first end, :desc)
    |> Enum.map(fn {cycle, usage} ->
      {cycle, PlausibleWeb.TextHelpers.format_date_range(usage.date_range), usage.total, limit}
    end)
  end

  defp get_plans(team_id) do
    Plausible.Repo.all(
      from ep in EnterprisePlan,
        where: ep.team_id == ^team_id,
        order_by: [desc: :id]
    )
  end

  defp format_bill_date(nil), do: "--"
  defp format_bill_date(date), do: PlausibleWeb.TextHelpers.format_date(date)

  defp number_format(unlimited) when unlimited in [-1, "unlimited", :unlimited] do
    "unlimited"
  end

  defp number_format(input) do
    PlausibleWeb.TextHelpers.number_format(input)
  end

  defp sanitize_params(params) do
    params
    |> Enum.map(&clear_param/1)
    |> Enum.reject(&(&1 == ""))
    |> Map.new()
  end

  defp clear_param({key, value}) when is_binary(value) do
    {key, String.trim(value)}
  end

  defp clear_param(other) do
    other
  end

  defp get_int_param(params, key) do
    param = Map.get(params, key)
    param = if param in ["", nil], do: "0", else: param

    case Integer.parse(param) do
      {integer, ""} -> integer
      _ -> 0
    end
  end

  defp update_features_to_list(params) do
    features =
      params["features[]"]
      |> Enum.reject(fn {_key, value} -> value == "false" or value == "" end)
      |> Enum.map(fn {key, _value} -> key end)

    Map.put(params, "features", features)
  end

  defp preview_number(n) do
    case Integer.parse("#{n}") do
      {n, ""} ->
        number_format(n) <>
          " (#{PlausibleWeb.StatsView.large_number_format(n)})"

      _ ->
        "0"
    end
  end

  attr :for, :any, required: true

  defp preview(assigns) do
    ~H"""
    <.input
      name={"#{@for.name}-preview"}
      label="Preview"
      autocomplete="off"
      width="w-[500]"
      readonly
      value={preview_number(@for.value)}
      class="bg-transparent border-0 p-0 m-0 text-sm w-full"
    />
    """
  end

  defp manual_subscribe_confirmation() do
    """
    Manually subscribe the customer to this enterprise plan?

    This creates a subscription outside of Paddle, which will have no information about it. \
    Use it only when the customer pays by bank transfer against an invoice.

    The plan's Paddle Plan ID will be replaced with "manual-subscription". \
    The subscription will be valid for one year starting today.
    """
  end

  defp extend_manual_subscription_confirmation(subscription) do
    extended_until = Date.shift(subscription.next_bill_date, year: 1)

    """
    Extend the manual subscription until #{format_bill_date(extended_until)}?

    Use it only after the customer has paid the invoice for the next year.
    """
  end

  defp manual_classic_subscription?(subscription) do
    Plausible.Billing.Subscription.manual_subscription?(subscription) and
      subscription.type == :classic
  end

  defp current_plan?(%{subscription: nil}, _plan), do: false

  defp current_plan?(%{subscription: subscription}, plan),
    do: Plans.subscribed_to_enterprise?(subscription, plan)
end
