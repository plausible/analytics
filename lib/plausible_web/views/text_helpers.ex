defmodule PlausibleWeb.TextHelpers do
  @moduledoc false

  @spec pretty_join([String.t()]) :: String.t()

  @doc """
  Turns a list of strings into a string and replaces the last comma
  with the word "and".

  ### Examples:

      iex> ["one"] |> PlausibleWeb.TextHelpers.pretty_join()
      "one"

      iex> ["one", "two"] |> PlausibleWeb.TextHelpers.pretty_join()
      "one and two"

      iex> ["one", "two", "three"] |> PlausibleWeb.TextHelpers.pretty_join()
      "one, two and three"
  """
  def pretty_join([str]), do: str

  def pretty_join(list) do
    [last_string | rest] = Enum.reverse(list)

    rest_string =
      rest
      |> Enum.reverse()
      |> Enum.join(", ")

    "#{rest_string} and #{last_string}"
  end

  def pretty_list(list) do
    list
    |> Enum.map(&String.replace("#{&1}", "_", " "))
    |> pretty_join()
  end

  def format_date_range(date_range) do
    "#{format_date(date_range.first)} - #{format_date(date_range.last)}"
  end

  def format_date(date) do
    Calendar.strftime(date, "%b %-d, %Y")
  end

  @doc """
  Describes how long ago a record was last used, for a `last_used_at` field
  of type `Plausible.LastUsedAt`, like connected apps, Plugins API tokens and
  user sessions.
  """
  @spec humanize_last_used(Ecto.Schema.t(), NaiveDateTime.t()) :: String.t()
  def humanize_last_used(record, now \\ NaiveDateTime.utc_now(:second)) do
    case Plausible.LastUsedAt.last_use(record) do
      :never ->
        "Never"

      :unknown ->
        "Unknown"

      last_used_at ->
        recording_interval = Plausible.LastUsedAt.recording_interval(record)
        age = NaiveDateTime.diff(now, last_used_at, :millisecond)
        estimated_age = estimated_age(age, recording_interval)

        cond do
          age < recording_interval ->
            "Less than #{duration_text(recording_interval)} ago"

          age < 2 * recording_interval ->
            "Less than #{duration_text(2 * recording_interval)} ago"

          age < to_timeout(hour: 1) ->
            "About #{duration_text(round(estimated_age / recording_interval) * recording_interval)} ago"

          age < to_timeout(day: 1) ->
            about_hours_ago(round(estimated_age / to_timeout(hour: 1)))

          true ->
            days_ago(round(estimated_age / to_timeout(day: 1)))
        end
    end
  end

  # The stored timestamp is only rewritten once it's older than
  # `recording_interval`, so the last actual use was somewhere between the
  # stored timestamp and `recording_interval` after it. Estimating it as the
  # middle of that range means the estimate is never off by more than half of
  # `recording_interval`, in either direction. The stored timestamp alone would
  # always make the use look older than it was, by up to the whole
  # `recording_interval`.
  defp estimated_age(age, recording_interval) do
    age - div(recording_interval, 2)
  end

  defp duration_text(milliseconds) do
    Plausible.Times.humanize_seconds(div(milliseconds, to_timeout(second: 1)))
  end

  defp about_hours_ago(1), do: "About 1 hour ago"
  defp about_hours_ago(hours), do: "About #{hours} hours ago"

  defp days_ago(1), do: "1 day ago"
  defp days_ago(days), do: "#{days} days ago"

  def number_format(number) when is_integer(number) do
    Cldr.Number.to_string!(number)
  end

  def number_format(other), do: other
end
