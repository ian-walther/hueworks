defmodule Hueworks.Control.Bootstrap.HomeAssistantTest do
  use Hueworks.DataCase, async: false

  alias Hueworks.Control.State
  alias Hueworks.Schemas.Bridge

  test "bootstrap reads each enabled Home Assistant bridge independently" do
    for host <- ["ha-one.invalid", "ha-two.invalid"] do
      insert_bridge!(%{
        type: :ha,
        name: host,
        host: host,
        credentials: %{},
        import_complete: true
      })
    end

    owner = self()

    start_observer!(fn id ->
      send(owner, {:read, Repo.get!(Bridge, id).host})
      :ok
    end)

    :ok = State.refresh()
    assert_receive {:read, "ha-one.invalid"}, 1_000
    assert_receive {:read, "ha-two.invalid"}, 1_000
  end
end
