defmodule Hueworks.Audit2StreamsBugHuntTest do
  @moduledoc """
  Failing reproductions for open findings in planning/bug-hunt/01-findings.md, found while
  auditing the second fix run's event-stream changes. Excluded from the default run; use
  `mix test --only bug_hunt`.
  """

  use Hueworks.DataCase, async: false

  alias Hueworks.Subscription.GenericEventStream

  # A connection that starts, stays up for a set time, and is then turned away: a broker
  # that accepts the login and drops the client a moment later (a second client using the
  # same client ID, a slow refusal).
  defmodule TurnedAwayConnection do
    def start_link(bridge) do
      lives_ms = Application.fetch_env!(:hueworks, :audit2_streams_lives_ms)
      listener = Application.fetch_env!(:hueworks, :audit2_streams_listener)
      send(listener, {:start_attempt, bridge.id, System.monotonic_time(:millisecond)})
      Task.start_link(fn -> Process.sleep(lives_ms) end)
    end

    def refresh(pid, _bridge), do: {:ok, pid}
  end

  setup do
    Application.put_env(:hueworks, :audit2_streams_listener, self())

    on_exit(fn ->
      Application.delete_env(:hueworks, :audit2_streams_listener)
      Application.delete_env(:hueworks, :audit2_streams_lives_ms)
    end)

    :ok
  end

  # `GenericEventStream.restart_after_down/3` calls a connection good, and restarts it after
  # the base delay with its count reset, when it lived at least as long as the delay its
  # bridge would wait now. With no stop counted yet that delay is the base delay, so a
  # connection that lasts longer than the base delay each time is never counted, and it is
  # retried at a flat rate for ever. The control shows the backoff the manager does apply
  # to a connection turned away at once.
  @tag capture_log: true
  test "a connection turned away after outliving the base delay is retried with growing delays" do
    # Control: turned away after 2 ms, with a 40 ms base delay.
    quick = gaps_between_attempts("quick", 2, 6)

    assert List.last(quick) >= 4 * hd(quick),
           "control: gaps #{inspect(quick, charlists: :as_lists)}"

    # Turned away after 120 ms, three base delays.
    slow = gaps_between_attempts("slow", 120, 6)

    assert List.last(slow) >= 2 * hd(slow),
           "the gaps between start attempts never grow: #{inspect(slow, charlists: :as_lists)} ms"
  end

  defp gaps_between_attempts(label, lives_ms, attempts) do
    Application.put_env(:hueworks, :audit2_streams_lives_ms, lives_ms)

    bridge =
      insert_bridge!(%{
        type: :z2m,
        name: "Broker #{label}",
        host: "broker-#{label}.audit2.test",
        credentials: %{},
        enabled: true
      })

    id = bridge.id
    name = :"audit2_streams_manager_#{label}"

    start_supervised!(
      {GenericEventStream,
       [
         name: name,
         bridge_type: :z2m,
         connection_module: TurnedAwayConnection,
         restart_delay_ms: 40,
         max_restart_delay_ms: 4_000
       ]},
      id: name
    )

    times =
      for _attempt <- 1..attempts do
        assert_receive {:start_attempt, ^id, at}, 6_000
        at
      end

    stop_supervised!(name)
    Repo.delete!(bridge)

    times
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.map(fn [earlier, later] -> later - earlier end)
  end
end
