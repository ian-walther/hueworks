defmodule Hueworks.DataCase do
  @moduledoc "Shares a SQLite sandbox with supervised test processes and resets runtime caches."
  use ExUnit.CaseTemplate

  alias Hueworks.Repo
  alias Hueworks.Schemas.Bridge

  using do
    quote do
      alias Hueworks.Repo
      import Ecto
      import Ecto.Changeset
      import Ecto.Query
      import Hueworks.DataCase
      import Hueworks.ImportTestHelpers
    end
  end

  setup tags do
    Hueworks.DataCase.setup_sandbox(tags)
    :ok
  end

  def setup_sandbox(%{async: true}) do
    raise ArgumentError,
          "Hueworks database-backed tests must run synchronously because SQLite permits only one writer"
  end

  def setup_sandbox(_tags) do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Hueworks.Repo, shared: true)
    :ok = HueworksApp.Cache.flush_all()
    clear_ets(:hueworks_desired_state)
    clear_ets(:hueworks_desired_state_revisions)
    clear_ets(:hueworks_desired_state_updated_at)
    clear_ets(:hueworks_control_state)
    clear_ets(:hueworks_control_state_observed_at)
    clear_ets(:hueworks_homekit_values)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
  end

  def start_observer!(observe) do
    tasks = ExUnit.Callbacks.start_supervised!({Task.Supervisor, []})

    ExUnit.Callbacks.start_supervised!(
      {Hueworks.Control.ImportRefresh,
       task_supervisor: tasks,
       recover_on_start: false,
       observe_fun: observe,
       refresh_fun: fn _ -> raise "unexpected import refresh" end}
    )
  end

  def insert_bridge!(attrs) when is_map(attrs) do
    %Bridge{}
    |> Bridge.changeset(attrs)
    |> Repo.insert!()
  end

  def restore_app_env(app, key, nil) do
    Application.delete_env(app, key)
  end

  def restore_app_env(app, key, value) do
    Application.put_env(app, key, value)
  end

  defp clear_ets(table) do
    if :ets.whereis(table) != :undefined do
      :ets.delete_all_objects(table)
    end

    :ok
  end
end
