defmodule Hueworks.Control.Executor.Pacing do
  @moduledoc false

  # Scheduling and dispatch must agree on eligibility. A busy bridge is woken
  # by its worker's reply, never by a polling timer.
  def next(state, bridge_id, queue, now, force \\ false) do
    cond do
      Map.has_key?(state.in_flight, bridge_id) or :queue.is_empty(queue) ->
        :none

      force ->
        {{:value, action}, rest} = :queue.out(queue)
        {now, action, rest}

      true ->
        bridge_at = ready_at(state.last_sent[bridge_id], state.bridge_rates[bridge_id], now)
        group_at = ready_at(state.last_group_sent[bridge_id], state.group_rates[bridge_id], now)
        pick(queue, bridge_at, group_at)
    end
  end

  defp ready_at(last, rate, now) when is_integer(last) and is_integer(rate) and rate > 0,
    do: max(now, last + max(div(1_000, rate), 1))

  defp ready_at(_, _, now), do: now

  # Only a group pacing gate allows a light to pass the head. A retry's
  # not_before still blocks everything behind it, including other groups.
  defp pick(queue, earliest, group_at) do
    {{:value, action}, rest} = :queue.out(queue)
    at = max(earliest, action.not_before)

    if action.type == :group and at < group_at do
      case behind_group(rest, at, group_at) do
        {light_at, light, remaining} when light_at < group_at ->
          {light_at, light, :queue.in_r(action, remaining)}

        _ ->
          {group_at, action, rest}
      end
    else
      {at, action, rest}
    end
  end

  defp behind_group(queue, at, group_at) do
    unless :queue.is_empty(queue), do: pick(queue, at, group_at)
  end
end
