defmodule Hueworks.ControlCasetaClientTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Hueworks.Control.CasetaClient.Connection

  @request %{
    "CommuniqueType" => "CreateRequest",
    "Header" => %{"Url" => "/zone/22/commandprocessor"}
  }

  defmodule FakeSSL do
    def connect(host, 8081, opts, _timeout) do
      owner = Keyword.fetch!(opts, :receiver)
      socket = {owner, make_ref()}
      Kernel.send(owner, {:connect, host, socket, opts})
      with :ok <- response(), do: {:ok, socket}
    end

    def send({owner, _} = socket, data) do
      Kernel.send(owner, {:send, socket, Jason.decode!(data)["Header"]})
      response()
    end

    def recv(_socket, 0, _timeout), do: response()

    def close({owner, _} = socket) do
      Kernel.send(owner, {:close, socket})
      :ok
    end

    defp response do
      receive do
        {:ssl_response, result} -> result
      after
        1_000 -> {:error, :fake_timeout}
      end
    end
  end

  setup context do
    owner = self()
    endpoint = start_supervised!({Agent, fn -> {:ok, "bridge", [receiver: owner]} end})

    pid =
      start_supervised!(
        {Connection,
         bridge_id: 3,
         idle_ms: Map.get(context, :idle_ms, 30_000),
         ssl: FakeSSL,
         lookup: fn %{bridge_id: 3} -> Agent.get(endpoint, & &1) end}
      )

    %{connection: pid, endpoint: endpoint}
  end

  test "the command socket starts passive and line-framed", %{connection: pid} do
    GenServer.cast(pid, :warm)
    assert_receive {:connect, _, _, opts}
    assert opts[:active] == false
    assert opts[:packet] == :line
    reply(pid, :ok)
  end

  test "an outage logs its cause once, without socket options or payloads", %{connection: pid} do
    log =
      capture_log(fn ->
        for _ <- 1..2 do
          task = request(pid)
          assert_receive {:connect, _, _, _}
          reply(pid, {:error, {:options, {:keyfile, "private/path"}}})
          assert {:error, {:options, _}} = Task.await(task)
        end

        :sys.get_state(pid)
        refute_received {:send, _, _}
      end)

    assert [_, _] = String.split(log, "caseta_command_disconnected bridge_id=3 reason=:options")
    refute log =~ "private/path"
    refute log =~ "commandprocessor"
  end

  test "a failed send is returned immediately and not replayed", %{connection: pid} do
    task = request(pid)
    socket = connected(pid)
    assert_receive {:send, ^socket, _}
    reply(pid, {:error, :closed})
    assert {:error, {:ssl_send, :closed}} = Task.await(task)
    assert_receive {:close, ^socket}
    refute_received {:send, _, _}
  end

  test "a timeout invalidates the socket, and replies must match the zone, tag and type", %{
    connection: pid
  } do
    first = request(pid)
    old = connected(pid)
    assert_receive {:send, ^old, previous}
    reply(pid, :ok)
    reply(pid, {:error, :timeout})
    assert {:error, :timeout} = Task.await(first)
    assert_receive {:close, ^old}

    second = request(pid)
    new = connected(pid)
    assert_receive {:send, ^new, current}
    assert current["ClientTag"] != previous["ClientTag"]
    reply(pid, :ok)
    respond(pid, previous)
    respond(pid, %{current | "Url" => "/zone/2/commandprocessor"})
    respond(pid, current, "ReadResponse")
    respond(pid, current, "CreateResponse", "400 Bad Request")
    assert {:error, {:http_error, "400 Bad Request", _}} = Task.await(second)

    # A bridge rejection, unlike a timeout, leaves the session usable.
    third = request(pid)
    assert_receive {:send, ^new, header}
    reply(pid, :ok)
    respond(pid, header)
    assert {:ok, %{connection_ms: 0}} = Task.await(third)
  end

  @tag idle_ms: 40
  test "an idle ping detects a dead bridge and reconnects without replaying a write", %{
    connection: pid
  } do
    GenServer.cast(pid, :warm)
    socket = connected(pid)
    assert_receive {:send, ^socket, %{"Url" => "/server/1/status/ping"}}, 500
    reply(pid, :ok)
    reply(pid, {:error, :closed})
    assert_receive {:close, ^socket}
    send(pid, :timeout)
    assert connected(pid) != socket
    refute_received {:send, _, _}
  end

  test "changed credentials replace the socket and disabling the bridge stops it", %{
    connection: pid,
    endpoint: endpoint
  } do
    GenServer.cast(pid, :warm)
    old = connected(pid)

    Agent.update(endpoint, fn {:ok, host, opts} ->
      {:ok, host, Keyword.put(opts, :keyfile, "new")}
    end)

    task = request(pid)
    assert_receive {:close, ^old}
    new = connected(pid)
    assert_receive {:send, ^new, header}
    reply(pid, :ok)
    respond(pid, header)
    assert {:ok, _} = Task.await(task)

    monitor = Process.monitor(pid)
    Agent.update(endpoint, fn _ -> {:error, :bridge_disabled} end)
    assert {:error, :bridge_disabled} = Connection.request(pid, @request)
    assert_received {:close, ^new}
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}
    refute_received {:send, _, _}
  end

  test "a worker lost during connection setup cannot send its old command", %{connection: pid} do
    task = request(pid)
    assert_receive {:connect, _, _, _}
    Task.shutdown(task, :brutal_kill)
    reply(pid, :ok)
    :sys.get_state(pid)
    refute_received {:send, _, _}
  end

  defp connected(pid) do
    assert_receive {:connect, _, socket, _}
    reply(pid, :ok)
    socket
  end

  defp request(pid), do: Task.async(fn -> Connection.request(pid, @request) end)
  defp reply(pid, result), do: send(pid, {:ssl_response, result})

  defp respond(pid, header, type \\ "CreateResponse", status \\ "201 Created") do
    msg = %{"CommuniqueType" => type, "Header" => Map.put(header, "StatusCode", status)}
    reply(pid, {:ok, Jason.encode!(msg) <> "\r\n"})
  end
end
