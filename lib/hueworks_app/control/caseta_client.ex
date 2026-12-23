defmodule Hueworks.Control.CasetaClient do
  @moduledoc """
  One private LEAP command socket per bridge. Import refresh warms it on startup
  and after import; a dispatch can also start it on demand. Pico events and
  observations use a separate connection and never wait on this one.
  """
  use Supervisor

  alias Hueworks.Control.CasetaClient.Connection
  alias Hueworks.RuntimeIO

  @registry __MODULE__.Registry
  @sessions __MODULE__.Sessions

  def start_link(_opts), do: Supervisor.start_link(__MODULE__, :ok, name: __MODULE__)

  @impl true
  def init(:ok) do
    Supervisor.init(
      [
        {Registry, keys: :unique, name: @registry},
        {DynamicSupervisor, strategy: :one_for_one, name: @sessions}
      ],
      strategy: :one_for_all
    )
  end

  def warm(bridge_id) do
    with {:ok, pid} <- session(bridge_id), do: GenServer.cast(pid, :warm)
  end

  def request(bridge_id, payload) do
    with {:ok, pid} <- session(bridge_id), do: Connection.request(pid, payload)
  catch
    :exit, _ -> {:error, :connection_unavailable}
  end

  def stop(bridge_id) do
    case Process.whereis(@registry) && GenServer.whereis(name(bridge_id)) do
      nil -> :ok
      pid -> DynamicSupervisor.terminate_child(@sessions, pid)
    end
  end

  defp session(bridge_id) do
    with :ok <- RuntimeIO.ensure_enabled() do
      name = name(bridge_id)

      case GenServer.whereis(name) do
        nil -> start_session(bridge_id, name)
        pid -> {:ok, pid}
      end
    end
  end

  defp start_session(bridge_id, name) do
    case DynamicSupervisor.start_child(@sessions, {Connection, bridge_id: bridge_id, name: name}) do
      {:error, {:already_started, pid}} -> {:ok, pid}
      result -> result
    end
  end

  defp name(id), do: {:via, Registry, {@registry, id}}
end
