defmodule PlausibleWeb.Components.Billing do
  @moduledoc false

  use PlausibleWeb, :component
  use Plausible

  require Plausible.Billing

  import PlausibleWeb.Components.Icons

  alias Plausible.Billing.{Plan, Plans, EnterprisePlan}

  attr :site, Plausible.Site, required: false, default: nil
  attr :current_user, Plausible.Auth.User, required: true
  attr :current_team, :any, required: true
  attr :locked?, :boolean, required: true
  attr :link_class, :string, default: ""
  slot :inner_block, required: true

  def feature_gate(assigns) do
    ~H"""
    <div id="feature-gate-inner-block-container" class={if(@locked?, do: "pointer-events-none")}>
      {render_slot(@inner_block)}
    </div>
    <div
      :if={@locked?}
      id="feature-gate-overlay"
      class="absolute backdrop-blur-[8px] bg-white/70 dark:bg-gray-800/50 inset-0 flex justify-center items-center"
    >
      <div class="px-6 flex flex-col items-center gap-y-3">
        <div class="flex-shrink-0 bg-white dark:bg-gray-700 max-w-max rounded-md p-2 border border-gray-200 dark:border-gray-600 text-indigo-500">
          <Heroicons.lock_closed solid class="size-6 -mt-px pb-px" />
        </div>
        <div class="flex flex-col gap-y-1.5 items-center">
          <h3 class="font-medium text-gray-900 dark:text-gray-100">
            Upgrade to unlock
          </h3>
          <span
            id="lock-notice"
            class="max-w-sm sm:max-w-md mb-2 text-sm text-gray-600 dark:text-gray-100/60 leading-normal text-center"
          >
            To access this feature,
            <.upgrade_call_to_action
              current_user={@current_user}
              current_team={@current_team}
              link_class={@link_class}
            />
          </span>
        </div>
      </div>
    </div>
    """
  end

  attr :usage, :map, required: true
  attr :limit, :any, required: true
  attr :total_pageview_usage_domain, :string, default: nil

  def render_monthly_pageview_usage(%{usage: usage} = assigns)
      when is_map_key(usage, :last_30_days) do
    ~H"""
    <.pageview_usage_period
      label="Total billable pageviews"
      usage={@usage.last_30_days}
      limit={@limit}
      period={:last_30_days}
      expanded={Enum.count(@usage.last_30_days.per_site) <= 1}
      total_pageview_usage_domain={@total_pageview_usage_domain}
    />
    """
  end

  def render_monthly_pageview_usage(assigns) do
    exceeded =
      Plausible.Billing.Quota.exceeded_cycles(assigns.usage, assigns.limit, with_margin: false)

    show_all = :last_cycle in exceeded or :current_cycle in exceeded

    assigns = assign(assigns, :show_all, show_all)

    ~H"""
    <div id="monthly_pageview_usage_container" class="flex flex-col gap-8">
      <.pageview_usage_period
        label={if @show_all, do: "Current cycle", else: "Total billable pageviews"}
        usage={@usage.current_cycle}
        limit={@limit}
        period={:current_cycle}
        expanded={not @show_all and Enum.count(@usage.current_cycle.per_site) <= 1}
        total_pageview_usage_domain={@total_pageview_usage_domain}
      />
      <%= if @show_all do %>
        <.pageview_usage_period
          label="Last cycle"
          usage={@usage.last_cycle}
          limit={@limit}
          period={:last_cycle}
          expanded={false}
          total_pageview_usage_domain={@total_pageview_usage_domain}
        />
        <.pageview_usage_period
          label="Cycle before last"
          usage={@usage.penultimate_cycle}
          limit={@limit}
          period={:penultimate_cycle}
          expanded={false}
          total_pageview_usage_domain={@total_pageview_usage_domain}
        />
      <% end %>
    </div>
    """
  end

  attr(:label, :string, required: true)
  attr(:usage, :map, required: true)
  attr(:limit, :any, required: true)
  attr(:period, :atom, required: true)
  attr(:expanded, :boolean, required: true)
  attr(:total_pageview_usage_domain, :string, default: nil)

  defp pageview_usage_period(assigns) do
    ~H"""
    <.usage_item
      progress_bar_id={"total_pageviews_#{@period}"}
      usage={@usage.total}
      limit={if @limit != :unlimited, do: @limit}
    >
      <:label>
        {@label}
        <.tooltip :if={@total_pageview_usage_domain} centered?={true}>
          <:tooltip_content>View billing period in dashboard</:tooltip_content>
          <.link
            href={dashboard_url(@total_pageview_usage_domain, @usage.date_range)}
            class="text-indigo-500 hover:text-indigo-600 dark:text-indigo-400 dark:hover:text-indigo-300"
            data-test-id="total-pageviews-dashboard-link"
          >
            <.external_link_icon class="ml-0.5 size-3.5 [&_path]:stroke-2" />
          </.link>
        </.tooltip>
      </:label>
      <.pageview_usage_breakdown
        open={@expanded}
        usage={@usage}
        period={@period}
        period_label={pageview_period_label(@period, @usage.date_range)}
      />
    </.usage_item>
    """
  end

  attr :progress_bar_id, :string, required: true
  attr :usage, :integer, required: true

  attr :limit, :any,
    required: true,
    doc: "An integer, `:unlimited`, or `nil` to show the usage alone, with no progress bar"

  attr :value_test_id, :string, default: nil
  slot :label, required: true
  slot :inner_block

  def usage_item(assigns) do
    ~H"""
    <div class="flex flex-col gap-2 min-w-0">
      <div class="flex justify-between items-baseline flex-wrap gap-x-3 text-sm font-medium text-gray-900 dark:text-gray-100">
        <span class="flex items-center gap-1">{render_slot(@label)}</span>
        <span data-test-id={@value_test_id}>
          {PlausibleWeb.TextHelpers.number_format(@usage)}
          <span :if={@limit} class="font-normal text-gray-500 dark:text-gray-400">
            / {if @limit == :unlimited,
              do: "Unlimited",
              else: PlausibleWeb.TextHelpers.number_format(@limit)}
          </span>
        </span>
      </div>
      <.usage_progress_bar
        :if={@limit}
        id={@progress_bar_id}
        usage={@usage}
        limit={@limit}
      />
      {render_slot(@inner_block)}
    </div>
    """
  end

  attr :open, :boolean, required: true
  attr :usage, :map, required: true
  attr :period, :atom, required: true
  attr :period_label, :string, required: true

  defp pageview_usage_breakdown(assigns) do
    ~H"""
    <.usage_breakdown open={@open} label={@period_label}>
      <ul role="list" class="flex flex-col gap-3">
        <.usage_breakdown_row
          id={"pageviews_#{@period}"}
          label={if Enum.empty?(@usage.per_site), do: "Pageviews", else: "Total pageviews"}
          value={@usage.pageviews}
        />
        <.usage_breakdown_row
          id={"custom_events_#{@period}"}
          label={if Enum.empty?(@usage.per_site), do: "Custom events", else: "Total custom events"}
          value={@usage.custom_events}
        />
      </ul>
      <div
        :if={not Enum.empty?(@usage.per_site)}
        id={"per_site_breakdown_#{@period}"}
        class="flex flex-col gap-3 border-t border-gray-200 dark:border-gray-700 pt-3 pl-5"
      >
        <div :for={{site, index} <- Enum.with_index(@usage.per_site)} class="flex flex-col gap-3">
          <hr :if={index > 0} class="border-gray-200 dark:border-gray-700" />
          <div class="flex justify-between flex-wrap font-medium">
            <span class="flex items-center gap-1 min-w-0">
              <span class="truncate">{site.domain}</span>
              <.tooltip centered?={true}>
                <:tooltip_content>View billing period in dashboard</:tooltip_content>
                <.link
                  href={dashboard_url(site.domain, @usage.date_range)}
                  class="shrink-0 text-indigo-500 hover:text-indigo-600 dark:text-indigo-400 dark:hover:text-indigo-300"
                >
                  <.external_link_icon class="ml-0.5 size-3.5 [&_path]:stroke-2" />
                </.link>
              </.tooltip>
            </span>
            <span class="shrink-0">{PlausibleWeb.TextHelpers.number_format(site.total)}</span>
          </div>
          <ul role="list" class="flex flex-col gap-3">
            <.usage_breakdown_row label="Pageviews" value={site.pageviews} />
            <.usage_breakdown_row label="Custom events" value={site.custom_events} />
          </ul>
        </div>
      </div>
    </.usage_breakdown>
    """
  end

  attr :per_hour, :list, required: true
  attr :limit, :integer, required: true

  def api_request_usage(assigns) do
    current_index = length(assigns.per_hour) - 1

    assigns =
      assign(assigns,
        hours: Enum.with_index(assigns.per_hour),
        current_hour: List.last(assigns.per_hour).hour,
        current_index: current_index,
        x_data:
          Jason.encode!(%{
            selected: current_index,
            counts: Enum.map(assigns.per_hour, & &1.count)
          })
      )

    ~H"""
    <div class="flex flex-col gap-2 min-w-0" x-data={@x_data}>
      <div aria-live="polite" class="text-sm font-medium text-gray-900 dark:text-gray-100">
        <div
          :for={{%{hour: hour, count: count}, index} <- @hours}
          x-show={"selected === #{index}"}
          x-cloak={index != @current_index}
          class="flex justify-between items-baseline flex-wrap gap-x-3"
        >
          <span>{api_request_hour_label(hour, @current_hour)}</span>
          <span>
            {PlausibleWeb.TextHelpers.number_format(count)}
            <span class="font-normal text-gray-500 dark:text-gray-400">
              / {PlausibleWeb.TextHelpers.number_format(@limit)}
            </span>
          </span>
        </div>
      </div>
      <div
        id="api-request-usage-chart"
        x-on:change="$dispatch('api-request-hour-selected')"
        class="mt-1 flex flex-col gap-2"
      >
        <fieldset>
          <legend class="sr-only">Requests per hour in the last 24 hours</legend>
          <div class="flex items-end gap-0.5 h-24 border-b border-gray-200 dark:border-gray-700">
            <.tooltip
              :for={{%{hour: hour, count: count}, index} <- @hours}
              hover_only?={true}
              interactive?={false}
              centered?={true}
              class="flex-1"
            >
              <:tooltip_content>
                <div class="flex flex-col gap-0.5">
                  <span class="font-semibold">
                    {Calendar.strftime(hour, "%H:00 UTC")} · {api_request_count_label(count)}
                  </span>
                  <span class="opacity-75">Click for details</span>
                </div>
              </:tooltip_content>
              <label class="relative flex flex-1 h-24 items-end cursor-pointer rounded-t-sm hover:bg-gray-100 has-checked:bg-gray-100 dark:hover:bg-gray-800 dark:has-checked:bg-gray-800 has-focus-visible:ring-2 has-focus-visible:ring-indigo-500 has-focus-visible:ring-offset-2 dark:has-focus-visible:ring-offset-gray-900">
                <input
                  type="radio"
                  name="api-request-usage-hour"
                  value={index}
                  checked={index == @current_index}
                  x-model.number="selected"
                  class="peer sr-only"
                />
                <span class="sr-only">
                  {api_request_hour_label(hour, @current_hour)}: {PlausibleWeb.TextHelpers.number_format(
                    count
                  )}
                </span>
                <span
                  :if={count > 0}
                  aria-hidden="true"
                  class={[
                    "w-full min-h-0.5 max-h-full rounded-t-sm origin-bottom animate-grow-y motion-reduce:animate-none",
                    if(count >= @limit,
                      do:
                        "bg-red-400 peer-checked:bg-red-500 dark:bg-red-500/60 dark:peer-checked:bg-red-500/90",
                      else:
                        "bg-indigo-400 peer-checked:bg-indigo-500 dark:bg-indigo-500/60 dark:peer-checked:bg-indigo-500/90"
                    )
                  ]}
                  style={"height: #{div(count * 100, max(@limit, 1))}%"}
                >
                </span>
              </label>
            </.tooltip>
          </div>
        </fieldset>
        <div
          aria-hidden="true"
          class="flex justify-between text-xs text-gray-500 dark:text-gray-400"
        >
          <span>24h ago</span>
          <span>Now</span>
        </div>
      </div>
      <div id="api-request-usage-breakdown">
        <.usage_breakdown
          open={false}
          disabled="counts[selected] === 0"
          x-on:api-request-hour-selected.window="open = true"
        >
          <div
            :for={{usage, index} <- @hours}
            :if={usage.count > 0}
            id={"api-request-usage-hour-#{index}"}
            x-show={"selected === #{index}"}
            x-cloak={index != @current_index}
            class="flex flex-col gap-3"
          >
            <section class="flex flex-col gap-3" data-breakdown="per-credential">
              <h3 class="font-medium">By credential</h3>
              <ul role="list" class="flex flex-col gap-3">
                <.usage_breakdown_row
                  :for={row <- usage.per_credential}
                  label={row.label}
                  value={row.count}
                />
              </ul>
            </section>
            <hr class="border-gray-200 dark:border-gray-700" />
            <section class="flex flex-col gap-3" data-breakdown="per-site">
              <h3 class="font-medium">By site</h3>
              <ul role="list" class="flex flex-col gap-3">
                <.usage_breakdown_row
                  :for={row <- usage.per_site}
                  label={row.label}
                  value={row.count}
                />
              </ul>
            </section>
          </div>
        </.usage_breakdown>
      </div>
    </div>
    """
  end

  def api_request_usage_skeleton(assigns) do
    ~H"""
    <div class="flex flex-col gap-2 min-w-0">
      <div class="flex justify-between items-center gap-x-3 text-sm font-medium text-gray-900 dark:text-gray-100">
        <span>Requests this hour</span>
        <.spinner />
        <span class="sr-only">Loading API usage</span>
      </div>
      <div aria-hidden="true" class="mt-1 flex flex-col gap-2">
        <div class="flex items-end gap-0.5 h-24 border-b border-gray-200 dark:border-gray-700">
          <span :for={_ <- 1..24} class="flex-1"></span>
        </div>
        <div class="flex justify-between text-xs text-gray-500 dark:text-gray-400">
          <span>24h ago</span>
          <span>Now</span>
        </div>
      </div>
      <.usage_breakdown open={false} disabled="true"></.usage_breakdown>
    </div>
    """
  end

  defp api_request_count_label(1), do: "1 request"

  defp api_request_count_label(count),
    do: "#{PlausibleWeb.TextHelpers.number_format(count)} requests"

  defp api_request_hour_label(hour, hour), do: "Requests this hour"

  defp api_request_hour_label(hour, current_hour) do
    next_hour = DateTime.add(hour, 1, :hour)
    hours_ago = div(DateTime.diff(current_hour, hour), 3600)

    "#{Calendar.strftime(hour, "%H:00")}–#{Calendar.strftime(next_hour, "%H:00")} UTC " <>
      "(#{hours_ago} #{if hours_ago == 1, do: "hour", else: "hours"} ago)"
  end

  attr :open, :boolean, required: true
  attr :label, :string, default: nil
  attr :disabled, :string, default: nil, doc: "Alpine expression that disables the toggle"
  attr :rest, :global
  slot :inner_block, required: true

  defp usage_breakdown(assigns) do
    assigns =
      assign(assigns,
        expanded: if(assigns.disabled, do: "open && !(#{assigns.disabled})", else: "open")
      )

    ~H"""
    <div class="flex flex-col gap-4" x-data={"{ open: #{@open} }"} {@rest}>
      <div class="flex justify-between items-center flex-wrap gap-x-3 gap-y-1 text-xs">
        <p :if={@label} class="text-gray-600 dark:text-gray-400">{@label}</p>
        <button
          type="button"
          class="ml-auto flex items-center gap-0.5 font-medium text-indigo-600 hover:text-indigo-700 dark:text-indigo-400 dark:hover:text-indigo-300 disabled:text-gray-400 dark:disabled:text-gray-500 disabled:cursor-default"
          x-on:click="open = !open"
          x-bind:disabled={@disabled}
          aria-expanded={to_string(@open)}
          x-bind:aria-expanded={@expanded}
        >
          <span x-text={"#{@expanded} ? 'Hide breakdown' : 'Show breakdown'"}>
            {if @open, do: "Hide breakdown", else: "Show breakdown"}
          </span>
          <Heroicons.chevron_down
            mini
            class={["size-3.5 translate-y-px transition-transform", @open && "rotate-180"]}
            x-bind:class={"{ 'rotate-180': #{@expanded} }"}
          />
        </button>
      </div>
      <div
        x-show={@expanded}
        x-cloak={!@open}
        class="flex flex-col gap-3 text-sm text-gray-900 dark:text-gray-100"
      >
        {render_slot(@inner_block)}
      </div>
    </div>
    """
  end

  attr :id, :string, default: nil
  attr :label, :string, required: true
  attr :value, :integer, required: true

  defp usage_breakdown_row(assigns) do
    ~H"""
    <li id={@id} class="flex justify-between items-baseline flex-wrap">
      <span class="flex items-baseline gap-1">
        <span class="w-4 shrink-0 text-center" aria-hidden="true">•</span>
        {@label}
      </span>
      <span class="ml-5">{PlausibleWeb.TextHelpers.number_format(@value)}</span>
    </li>
    """
  end

  defp dashboard_url(nil, _date_range), do: nil

  defp dashboard_url(domain, date_range) do
    base = stats_path(domain)

    base <>
      "?period=custom&from=#{Date.to_iso8601(date_range.first)}&to=#{Date.to_iso8601(date_range.last)}"
  end

  defp pageview_period_label(:last_30_days, date_range),
    do: "#{PlausibleWeb.TextHelpers.format_date_range(date_range)} (last 30 days)"

  defp pageview_period_label(_past_cycle, date_range),
    do: PlausibleWeb.TextHelpers.format_date_range(date_range)

  @doc """
  Renders a color-coded progress bar based on usage percentage.

  Color scheme:
  - 0-90%: Green (healthy usage)
  - 91-99%: Gradient from green through yellow to orange (approaching limit)
  - 100%: Gradient from green through orange to red (at limit)
  """
  attr(:usage, :integer, required: true)
  attr(:limit, :any, required: true)
  attr(:rest, :global)

  def usage_progress_bar(assigns) do
    percentage = calculate_percentage(assigns.usage, assigns.limit)

    assigns =
      assigns
      |> assign(:percentage, percentage)
      |> assign(:color_class, progress_bar_color_from_percentage(percentage, assigns.limit))

    ~H"""
    <div class="w-full bg-gray-200 rounded-full h-1.5 dark:bg-gray-700" {@rest}>
      <div
        class={["h-1.5 rounded-full transition-all duration-300", @color_class]}
        style={"width: #{@percentage}%"}
      >
      </div>
    </div>
    """
  end

  defp calculate_percentage(_usage, :unlimited), do: 0
  defp calculate_percentage(_usage, 0), do: 0

  defp calculate_percentage(usage, limit) when is_number(limit) do
    percentage = usage / limit * 100
    min(percentage, 100.0) |> Float.round(1)
  end

  defp progress_bar_color_from_percentage(_percentage, :unlimited),
    do: "bg-green-500 dark:bg-green-600"

  defp progress_bar_color_from_percentage(_percentage, 0), do: "bg-gray-200 dark:bg-gray-700"

  defp progress_bar_color_from_percentage(percentage, _limit) when is_number(percentage) do
    cond do
      percentage >= 100.0 ->
        "bg-gradient-to-r from-green-500 via-orange-500 via-[80%] to-red-500 dark:from-green-600 dark:via-orange-600 dark:to-red-600"

      percentage >= 91 ->
        "bg-gradient-to-r from-green-500 via-yellow-500 via-[80%] to-orange-500 dark:from-green-600 dark:via-yellow-600 dark:to-orange-600"

      true ->
        "bg-green-500 dark:bg-green-600"
    end
  end

  def present_enterprise_plan(assigns) do
    ~H"""
    <ul class="w-full py-4">
      <li>
        Up to <b>{present_limit(@plan, :monthly_pageview_limit)}</b> monthly pageviews
      </li>
      <li>
        Up to <b>{present_limit(@plan, :site_limit)}</b> sites
      </li>
      <li>
        Up to <b>{present_limit(@plan, :hourly_api_request_limit)}</b> hourly api requests
      </li>
    </ul>
    """
  end

  defp present_limit(enterprise_plan, key) do
    enterprise_plan
    |> Map.fetch!(key)
    |> PlausibleWeb.StatsView.large_number_format()
  end

  attr :id, :string, required: true
  attr :paddle_product_id, :string, required: true
  attr :checkout_disabled, :boolean, default: false
  attr :user, :map, required: true
  attr :team, :map, default: nil
  attr :confirm_message, :any, default: nil
  slot :inner_block, required: true

  def paddle_button(assigns) do
    {checkout_disabled, js_action_expr} =
      case start_checkout_expr(assigns.paddle_product_id, assigns.team, assigns.user) do
        {:ok, expr} -> {assigns.checkout_disabled, expr}
        {:error, _} -> {true, ""}
      end

    confirmed =
      if assigns.confirm_message, do: "confirm(\"#{assigns.confirm_message}\")", else: "true"

    assigns =
      assigns
      |> assign(:confirmed, confirmed)
      |> assign(:js_action_expr, js_action_expr)
      |> assign(:checkout_disabled, checkout_disabled)

    ~H"""
    <button
      id={@id}
      onclick={"if (#{@confirmed}) {#{@js_action_expr}}"}
      class={[
        "text-sm w-full mt-6 block rounded-md py-2 px-3 text-center font-semibold leading-6 text-white transition-colors duration-150",
        !@checkout_disabled && "bg-indigo-600 hover:bg-indigo-500",
        @checkout_disabled && "pointer-events-none bg-gray-400 dark:bg-gray-600"
      ]}
    >
      {render_slot(@inner_block)}
    </button>
    """
  end

  defp start_checkout_expr(paddle_product_id, team, user) do
    case Plausible.Teams.Billing.new_subscription_type(team) do
      :classic -> {:ok, start_paddle_checkout_expr(paddle_product_id, team, user)}
      :billing -> start_billing_checkout_expr(paddle_product_id, team, user)
    end
  end

  defp start_billing_checkout_expr(paddle_product_id, team, user) do
    with {:ok, price_id} <- Plausible.Billing.billing_price_id(team && team.id, paddle_product_id) do
      custom_data =
        if team, do: %{user_id: user.id, team_id: team.id}, else: %{user_id: user.id}

      checkout_params =
        Jason.encode!(%{
          items: [%{priceId: price_id, quantity: 1}],
          customer: %{email: user.email},
          customData: custom_data,
          settings: %{
            displayMode: "overlay",
            allowLogout: false,
            successUrl: PlausibleWeb.Endpoint.url() <> ~p"/billing/upgrade-success"
          }
        })

      {:ok, "Paddle.Checkout.open(#{checkout_params})"}
    end
  end

  attr :team, :map, default: nil

  def paddle_script(assigns) do
    ~H"""
    <%= case Plausible.Teams.Billing.new_subscription_type(@team) do %>
      <% :classic -> %>
        <.paddle_classic_script />
      <% :billing -> %>
        <.paddle_billing_script />
    <% end %>
    """
  end

  defp paddle_billing_script(assigns) do
    assigns =
      assigns
      |> assign(:sandbox_mode?, Plausible.Billing.PaddleBilling.sandbox_mode?())
      |> assign(:client_token, Plausible.Billing.PaddleBilling.client_token())

    ~H"""
    <script type="text/javascript" src="https://cdn.paddle.com/paddle/v2/paddle.js">
    </script>
    <script :if={@sandbox_mode?}>
      Paddle.Environment.set("sandbox")
    </script>
    <script data-token={@client_token}>
      Paddle.Initialize({token: document.currentScript.dataset.token})
    </script>
    """
  end

  if Mix.env() == :dev do
    def start_paddle_checkout_expr(paddle_product_id, _team, _user) do
      "window.location = '#{~p"/dev/billing/create-subscription-form/#{paddle_product_id}"}'"
    end

    defp paddle_classic_script(assigns), do: ~H""
  else
    def start_paddle_checkout_expr(paddle_product_id, team, user) do
      passthrough =
        if team do
          "ee:#{ee?()};user:#{user.id};team:#{team.id}"
        else
          "ee:#{ee?()};user:#{user.id}"
        end

      paddle_checkout_params =
        Jason.encode!(%{
          product: paddle_product_id,
          email: user.email,
          disableLogout: true,
          passthrough: passthrough,
          success: ~p"/billing/upgrade-success",
          theme: "none"
        })

      "Paddle.Checkout.open(#{paddle_checkout_params})"
    end

    defp paddle_classic_script(assigns) do
      ~H"""
      <script type="text/javascript" src="https://cdn.paddle.com/paddle/paddle.js">
      </script>
      <script :if={Application.get_env(:plausible, :environment) == "staging"}>
        Paddle.Environment.set('sandbox')
      </script>
      <script>
        Paddle.Setup({vendor: <%= Application.get_env(:plausible, :paddle_classic) |> Keyword.fetch!(:vendor_id) %> })
      </script>
      """
    end
  end

  attr :link_class, :string, default: ""
  attr :current_team, :any, required: true
  attr :current_user, :atom, required: true

  def upgrade_call_to_action(assigns) do
    user = assigns.current_user
    site = assigns[:site]
    team = Plausible.Teams.with_subscription(assigns.current_team)

    current_role =
      cond do
        not is_nil(site) ->
          case Plausible.Teams.Memberships.site_role(site, user) do
            {:ok, {_, site_role}} -> site_role
            _ -> nil
          end

        not is_nil(team) ->
          case Plausible.Teams.Memberships.team_role(team, user) do
            {:ok, team_role} -> team_role
            _ -> nil
          end

        true ->
          nil
      end

    upgrade_assistance_required? =
      case Plans.get_subscription_plan(team && team.subscription) do
        %Plan{kind: :business} -> true
        %EnterprisePlan{} -> true
        _ -> false
      end

    cond do
      not is_nil(current_role) and current_role not in Plausible.Billing.allowed_roles() ->
        ~H"ask your team owner to upgrade their subscription."

      upgrade_assistance_required? ->
        ~H"""
        contact
        <.styled_link href="mailto:hello@plausible.io" class={"font-medium " <> @link_class}>
          hello@plausible.io
        </.styled_link>
        to upgrade your subscription.
        """

      true ->
        ~H"""
        <.styled_link
          class={"inline-block font-medium " <> @link_class}
          href={~p"/billing/choose-plan"}
        >
          upgrade your subscription.
        </.styled_link>
        """
    end
  end
end
