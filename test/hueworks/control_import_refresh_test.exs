defmodule Hueworks.Control.ImportRefreshTest do
  use Hueworks.DataCase, async: false

  alias Hueworks.Control.{BridgeRefresh, ImportRefresh, State}
  alias Hueworks.DomainEvents

  setup do
    previous = Application.get_env(:hueworks, :runtime_io_disabled)
    Application.put_env(:hueworks, :runtime_io_disabled, false)
    on_exit(fn -> restore_app_env(:hueworks, :runtime_io_disabled, previous) end)
    Phoenix.PubSub.subscribe(Hueworks.PubSub, "bridge_runtime_refresh")
    :ok
  end

  test "an offline bridge does not block another bridge and retry errors are sanitized" do
    owner = self()

    runtime =
      runtime(fn id ->
        send(owner, {:started, id, self()})
        receive do: ({:finish, result} -> result)
      end)

    DomainEvents.bridge_import_applied(1)
    DomainEvents.bridge_import_applied(2)
    assert_receive {:started, 1, first}, 1_000
    assert_receive {:started, 2, second}, 1_000
    send(second, {:finish, :ok})
    assert_receive {:bridge_runtime_refresh, 2, %{state: :ready}}, 1_000
    send(first, {:finish, {:error, "secret-token-and-private-response"}})

    assert_receive {:bridge_runtime_refresh, 1, %{state: :retrying, error: :refresh_failed}},
                   1_000

    refute inspect(ImportRefresh.status(1, runtime)) =~ "secret-token"
  end

  test "imports arriving during a task coalesce into one subsequent refresh" do
    owner = self()

    runtime =
      runtime(fn id ->
        send(owner, {:started, id, self()})
        receive do: (:finish -> :ok)
      end)

    DomainEvents.bridge_import_applied(1)
    assert_receive {:started, 1, first}, 1_000
    for _ <- 1..5, do: DomainEvents.bridge_import_applied(1)
    assert %{state: :refreshing} = ImportRefresh.status(1, runtime)
    refute_receive {:started, 1, _}, 20
    send(first, :finish)
    assert_receive {:started, 1, second}, 1_000
    assert first != second
    send(second, :finish)
    assert_receive {:bridge_runtime_refresh, 1, %{state: :ready}}, 1_000
    refute_receive {:started, 1, _}, 30
  end

  test "a reconnect cannot downgrade a pending import or interrupt a running snapshot" do
    owner = self()

    work = fn kind ->
      fn id ->
        send(owner, {kind, id, self()})
        receive do: (:finish -> :ok)
      end
    end

    runtime(work.(:import), name: ImportRefresh, observe_fun: work.(:snapshot))
    ImportRefresh.stream_ready(1)
    assert_receive {:snapshot, 1, first}
    DomainEvents.bridge_import_applied(1)
    ImportRefresh.stream_ready(1)
    assert %{state: :refreshing} = ImportRefresh.status(1)
    refute_received {:import, 1, _}
    send(first, :finish)
    assert_receive {:import, 1, second}
    send(second, :finish)
    assert_receive {:bridge_runtime_refresh, 1, %{state: :ready}}
    refute_received {:snapshot, 1, _}
  end

  test "a real disconnect during an import still requires a catch-up read" do
    owner = self()

    runtime(
      fn _ ->
        send(owner, {:reading, self()})
        receive do: (:finish -> :ok)
      end,
      name: ImportRefresh,
      observe_fun: fn id ->
        send(owner, {:snapshot, id})
        :ok
      end
    )

    DomainEvents.bridge_import_applied(1)
    assert_receive {:reading, task}
    ImportRefresh.stream_ready(1, :join_import)
    ImportRefresh.stream_ready(1)
    assert %{state: :refreshing} = ImportRefresh.status(1)
    refute_received {:snapshot, _}
    send(task, :finish)
    assert_receive {:snapshot, 1}
    assert_receive {:bridge_runtime_refresh, 1, %{state: :ready}}
    refute_received {:snapshot, _}
  end

  test "stream readiness does not replace a failed import retry with a read-only pass" do
    owner = self()

    runtime(
      fn id ->
        send(owner, {:import, id})
        {:error, :indexes}
      end,
      name: ImportRefresh,
      retry_ms: 100,
      observe_fun: fn id -> send(owner, {:snapshot, id}) end
    )

    DomainEvents.bridge_import_applied(1)
    assert_receive {:import, 1}
    assert_receive {:bridge_runtime_refresh, 1, %{state: :retrying}}
    ImportRefresh.stream_ready(1)
    assert_receive {:import, 1}, 1_000
    refute_received {:snapshot, 1}
  end

  test "calibration does not schedule import hydration or restart a subscription" do
    owner = self()
    server = runtime(fn id -> send(owner, {:unexpected_refresh, id}) end)
    DomainEvents.bridge_calibration_changed(1)
    assert ImportRefresh.status(1, server) == nil
    refute_receive {:unexpected_refresh, 1}
  end

  test "a timeout kills the old task before retrying" do
    owner = self()

    runtime(
      fn _ ->
        send(owner, {:started, self()})
        receive do: (:finish -> :ok)
      end,
      timeout_ms: 100,
      retry_ms: 10
    )

    DomainEvents.bridge_import_applied(1)
    assert_receive {:started, first}, 1_000
    monitor = Process.monitor(first)
    assert_receive {:DOWN, ^monitor, :process, ^first, :killed}, 1_000
    assert_receive {:bridge_runtime_refresh, 1, %{state: :retrying, error: :timeout}}, 1_000
    assert_receive {:started, second}, 1_000
    send(second, :finish)
    assert_receive {:bridge_runtime_refresh, 1, %{state: :ready}}, 1_000
  end

  test "a task crash does not kill the refresh service" do
    owner = self()

    runtime =
      runtime(
        fn _ ->
          send(owner, {:started, self()})
          receive do: (:finish -> :ok)
        end,
        retry_ms: 10
      )

    DomainEvents.bridge_import_applied(1)
    assert_receive {:started, first}, 1_000
    Process.exit(first, :kill)
    assert_receive {:bridge_runtime_refresh, 1, %{state: :retrying, error: :task_exit}}, 1_000
    assert_receive {:started, second}, 1_000
    send(second, :finish)
    assert_receive {:bridge_runtime_refresh, 1, %{state: :ready}}, 1_000
    assert Process.alive?(runtime)
  end

  test "a new import cancels an old retry timer" do
    owner = self()

    runtime(
      fn _ ->
        send(owner, {:started, self()})
        receive do: ({:finish, result} -> result)
      end,
      retry_ms: 150
    )

    DomainEvents.bridge_import_applied(1)
    assert_receive {:started, first}, 1_000
    send(first, {:finish, {:error, :indexes}})
    assert_receive {:bridge_runtime_refresh, 1, %{state: :retrying}}, 1_000
    DomainEvents.bridge_import_applied(1)
    assert_receive {:started, second}, 1_000
    send(second, {:finish, :ok})
    assert_receive {:bridge_runtime_refresh, 1, %{state: :ready}}, 1_000
    refute_receive {:started, _}, 200
  end

  test "runtime-I/O-disabled mode skips both automatic and ad hoc refresh" do
    owner = self()
    runtime(fn _ -> send(owner, :unexpected_io) end)
    Application.put_env(:hueworks, :runtime_io_disabled, true)
    DomainEvents.bridge_import_applied(1)
    assert_receive {:bridge_runtime_refresh, 1, %{state: :disabled}}, 1_000
    assert :disabled = BridgeRefresh.run(1)
    refute_receive :unexpected_io, 30
  end

  test "disabling runtime I/O before retry prevents another network attempt" do
    owner = self()

    runtime(
      fn _ ->
        send(owner, :attempt)
        {:error, :observations}
      end,
      retry_ms: 100
    )

    DomainEvents.bridge_import_applied(1)
    assert_receive :attempt, 1_000
    assert_receive {:bridge_runtime_refresh, 1, %{state: :retrying}}, 1_000
    Application.put_env(:hueworks, :runtime_io_disabled, true)
    assert_receive {:bridge_runtime_refresh, 1, %{state: :disabled}}, 1_000
    refute_receive :attempt, 30
  end

  test "deleted and disabled bridges are skipped without contacting a transport" do
    bridge =
      insert_bridge!(%{
        type: :hue,
        name: "Disabled",
        host: "never-contact.invalid",
        credentials: %{"app_key" => "test-key"},
        enabled: false
      })

    assert :skipped = BridgeRefresh.run(bridge.id)
    Repo.delete!(bridge)
    assert :skipped = BridgeRefresh.run(bridge.id)
  end

  test "normal shutdown cancels active tasks" do
    owner = self()

    runtime(fn _ ->
      send(owner, {:started, self()})
      Process.sleep(:infinity)
    end)

    DomainEvents.bridge_import_applied(1)
    assert_receive {:started, task}, 1_000
    monitor = Process.monitor(task)
    stop_supervised!(ImportRefresh)
    assert_receive {:DOWN, ^monitor, :process, ^task, :killed}, 1_000
  end

  test "startup recovers imported bridges without replaying an import" do
    bridge =
      insert_bridge!(%{
        type: :hue,
        name: "Imported",
        host: "unused.invalid",
        credentials: %{"api_key" => "key"},
        import_complete: true
      })

    id = bridge.id
    owner = self()

    runtime(
      fn id ->
        send(owner, {:recovered, id})
        :ok
      end,
      recover_on_start: true
    )

    assert_receive {:recovered, ^id}, 1_000
    assert_receive {:bridge_runtime_refresh, ^id, %{state: :ready}}, 1_000
  end

  test "a connected bridge without any imported inventory needs no observation job" do
    bridge =
      insert_bridge!(%{
        type: :z2m,
        name: "New",
        host: "unused.invalid",
        credentials: %{"base_topic" => "test"},
        import_complete: false
      })

    assert :skipped = BridgeRefresh.observe(bridge.id)
  end

  test "refresh requests before migrations do not crash the coordinator" do
    # This schema change rolls back with the sandbox transaction.
    Ecto.Adapters.SQL.query!(Repo, "ALTER TABLE bridges RENAME TO pending_bridges")
    server = runtime(fn _ -> :ok end, name: ImportRefresh)

    assert :ok = State.refresh()
    assert :ok = ImportRefresh.observe_all(:restart)
    assert ImportRefresh.status(1, server) == nil
  end

  test "physical refresh includes a bridge with entities even without an import marker" do
    bridge =
      insert_bridge!(%{
        type: :hue,
        name: "Populated",
        host: "unused.invalid",
        credentials: %{"api_key" => "key"},
        import_complete: false
      })

    id = bridge.id

    Repo.insert!(%Hueworks.Schemas.Light{
      source: :hue,
      source_id: "1",
      name: "Desk",
      bridge_id: id
    })

    owner = self()

    runtime(fn _ -> :ok end,
      name: ImportRefresh,
      observe_fun: fn id ->
        send(owner, {:snapshot, id})
        :ok
      end
    )

    State.refresh()
    assert_receive {:snapshot, ^id}, 500
  end

  test "physical refresh includes Caseta and runs independently of a stalled Hue read" do
    hue =
      insert_bridge!(%{
        type: :hue,
        name: "Hue",
        host: "hue.invalid",
        credentials: %{"api_key" => "key"},
        import_complete: true
      })

    caseta =
      insert_bridge!(%{
        type: :caseta,
        name: "Caseta",
        host: "caseta.invalid",
        credentials: %{
          "cert_path" => "test-cert",
          "key_path" => "test-key",
          "cacert_path" => "test-ca"
        },
        import_complete: true
      })

    owner = self()
    hue_id = hue.id
    caseta_id = caseta.id

    runtime(fn _ -> flunk("physical refresh should not replace any connection") end,
      name: ImportRefresh,
      observe_fun: fn id ->
        send(owner, {:observing, id, self()})
        if id == hue_id, do: receive(do: (:done -> :ok)), else: :ok
      end
    )

    assert :ok = State.refresh()
    assert_receive {:observing, ^caseta_id, _}, 500
    assert_receive {:observing, ^hue_id, worker}
    assert_receive {:bridge_runtime_refresh, ^caseta_id, %{state: :ready}}
    send(worker, :done)
    assert_receive {:bridge_runtime_refresh, ^hue_id, %{state: :ready}}
  end

  test "supervision cancels orphan tasks when the coordinator is killed" do
    owner = self()

    start_supervised!(
      {ImportRefresh.Supervisor,
       [
         name: :test_refresh_tree,
         worker_name: :test_refresh_worker,
         task_supervisor: :test_refresh_tasks,
         recover_on_start: false,
         refresh_fun: fn _ ->
           send(owner, {:started, self()})
           Process.sleep(:infinity)
         end
       ]}
    )

    DomainEvents.bridge_import_applied(1)
    assert_receive {:started, task}, 1_000
    monitor = Process.monitor(task)
    Process.exit(Process.whereis(:test_refresh_worker), :kill)
    assert_receive {:DOWN, ^monitor, :process, ^task, _}, 1_000
  end

  defp runtime(refresh, opts \\ []) do
    tasks = start_supervised!({Task.Supervisor, []})

    start_supervised!(
      {ImportRefresh,
       Keyword.merge(
         [
           name: :runtime_refresh_test,
           refresh_fun: refresh,
           task_supervisor: tasks,
           retry_ms: 1_000,
           recover_on_start: false
         ],
         opts
       )}
    )
  end
end
