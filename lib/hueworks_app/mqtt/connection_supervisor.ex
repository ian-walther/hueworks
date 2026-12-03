defmodule Hueworks.Mqtt.ConnectionSupervisor do
  @moduledoc """
  HueWorks-owned home for every long-lived Tortoise MQTT connection.

  Tortoise's own `Tortoise.Supervisor` restarts a stopped connection at once as a
  `:transient` child, so a broker that refuses the CONNECT exhausts its restart intensity
  in milliseconds and takes every MQTT client, and then the `:tortoise` application, down
  with it. Connections here are `:temporary`: nothing restarts them, and the process that
  started each one (an event stream, the export, a snapshot, the control client) decides
  when to retry.

  `start_child/1` and `terminate_child/2` match `Tortoise.Supervisor.start_child/1` and
  `DynamicSupervisor.terminate_child/2`, so the existing configuration seams accept it.
  """

  use DynamicSupervisor

  def start_link(opts \\ []) do
    DynamicSupervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts), do: DynamicSupervisor.init(strategy: :one_for_one)

  @doc "Starts a Tortoise connection that is never restarted."
  def start_child(connection_opts) when is_list(connection_opts) do
    DynamicSupervisor.start_child(__MODULE__, {Tortoise.Connection, temporary(connection_opts)})
  end

  def terminate_child(supervisor \\ __MODULE__, pid) when is_pid(pid) do
    DynamicSupervisor.terminate_child(supervisor, pid)
  end

  @doc """
  Marks connection options `:temporary`. `Tortoise.Connection.child_spec/1` reads the
  `:restart` option, so the child stays temporary under whichever supervisor starts it.
  """
  def temporary(connection_opts), do: Keyword.put(connection_opts, :restart, :temporary)
end
