defmodule Hueworks.AuditHomeKitPicoBugHuntTest do
  @moduledoc """
  Open findings from the audit of the bug-hunt fixes: the stored HomeKit identity (BH-HK-9)
  and Pico buttons that still hold a legacy light list (BH-PIC-8). See
  `planning/bug-hunt/01-findings.md`. Every test here is tagged `:bug_hunt`, is excluded
  from the default run, and is expected to fail until its finding is fixed.

      mix test test/hueworks/audit_homekit_pico_bug_hunt_test.exs --only bug_hunt

  Nothing here leaves the machine. The HomeKit tests read and write pairing stores and
  identity files in temporary directories they create and remove, and the executor is off,
  so the Pico tests compare committed desired state only.
  """

  use Hueworks.DataCase, async: false

  alias Hueworks.Control.{DesiredState, State}
  alias Hueworks.HomeKit.{Identity, PairingState}
  alias Hueworks.Picos
  alias Hueworks.Schemas.{Area, Light, PicoButton, PicoDevice}
  alias Hueworks.Schemas.PicoButton.ActionConfig

  defmodule NotPairedStub do
    def paired?(_data_path), do: false
  end

  # -- BH-HK-9 ---------------------------------------------------------------------------

  describe "BH-HK-9: a paired install keeps its HomeKit identity" do
    setup do
      previous_name = System.get_env("HUEWORKS_INSTANCE_NAME")
      previous_module = Application.fetch_env(:hueworks, :homekit_pairing_state_module)

      # The derived identity is a function of the instance name; these tests read real
      # pairing stores from temporary directories.
      System.put_env("HUEWORKS_INSTANCE_NAME", "audit-identity")
      Application.put_env(:hueworks, :homekit_pairing_state_module, PairingState)

      on_exit(fn ->
        if previous_name,
          do: System.put_env("HUEWORKS_INSTANCE_NAME", previous_name),
          else: System.delete_env("HUEWORKS_INSTANCE_NAME")

        case previous_module do
          {:ok, module} -> Application.put_env(:hueworks, :homekit_pairing_state_module, module)
          :error -> Application.delete_env(:hueworks, :homekit_pairing_state_module)
        end
      end)

      :ok
    end

    # `Identity.create/2` writes a random identity whenever the paired check answers false,
    # and `PairingState.paired?/1` answers false when it cannot open the store. CubDB holds
    # an exclusive lock on the store file, so "cannot open" includes "another process is
    # reading it at this moment": a Config or Integrations page mount, a second tab, or the
    # bridge's own check. The random identity is then stored for good and the bridge
    # re-identifies. "Could not read the store" must never be taken for "not paired".
    test "a paired install keeps its identity when the pairing store is open elsewhere at the first load" do
      # Control: an install with no pairings gets a random identity, stored once.
      fresh_path = data_path("fresh")
      fresh = Identity.load(fresh_path)
      assert well_formed?(fresh)
      assert Identity.load(fresh_path) == fresh
      assert Identity.load(data_path("fresh-again")) != fresh

      # Control: a paired store with no identity file keeps the values every paired install
      # under this instance name derived before identities were stored.
      derived = Identity.load(paired_store!(data_path("paired")))
      assert well_formed?(derived)
      assert Identity.load(paired_store!(data_path("paired-again"))) == derived
      assert derived != fresh

      # Control: an unpaired store that is open elsewhere at the first load is not given the
      # derived values, which every install under this instance name shares. (Reading
      # "could not read the store" as "paired" is not the fix.)
      empty_busy_path = empty_store!(data_path("unpaired-busy"))
      {:ok, empty_reader} = CubDB.start(empty_busy_path)
      on_exit(fn -> if Process.alive?(empty_reader), do: CubDB.stop(empty_reader) end)
      _answered = Identity.load(empty_busy_path)
      :ok = CubDB.stop(empty_reader)
      unpaired = Identity.load(empty_busy_path)
      assert well_formed?(unpaired)
      assert unpaired != derived
      assert Identity.load(empty_busy_path) == unpaired

      # Another process is inside the paired check: it has the store open for a moment.
      busy_path = paired_store!(data_path("paired-busy"))
      {:ok, reader} = CubDB.start(busy_path)
      on_exit(fn -> if Process.alive?(reader), do: CubDB.stop(reader) end)
      answered_while_busy = Identity.load(busy_path)
      :ok = CubDB.stop(reader)

      # Control: the store is readable again and still holds its pairing.
      assert PairingState.paired?(busy_path)

      stored = Identity.load(busy_path)

      assert stored == derived,
             "a paired install whose pairing store was open elsewhere during the first " <>
               "load was given a new identity: answered #{inspect(answered_while_busy)} " <>
               "while the store was busy and has #{inspect(stored)} stored afterwards; " <>
               "the identity it was paired with is #{inspect(derived)}"

      # The same thing as it happens in the app: two first loads at the same moment.
      for round <- 1..10 do
        race_path = paired_store!(data_path("paired-race-#{round}"))

        loads =
          for _caller <- 1..2 do
            Task.async(fn ->
              receive do
                :go -> Identity.load(race_path)
              end
            end)
          end

        Enum.each(loads, &send(&1.pid, :go))
        Task.await_many(loads, 5_000)

        assert Identity.load(race_path) == derived,
               "two first loads at the same moment stored a new identity for a paired " <>
                 "install (round #{round})"
      end
    end

    # `Identity.load/1` reads the file (`:enoent` through a dangling link), goes to create
    # it, gets `:eexist` from the link, and calls itself again without end. The bridge's
    # first build and both config pages call it. The stub keeps the pairing store out of the
    # loop, so stopping the looping call leaves nothing open.
    @tag timeout: 10_000
    test "an identity.json that is a dangling link gets a stable answer instead of a loop" do
      Application.put_env(:hueworks, :homekit_pairing_state_module, NotPairedStub)

      # Control: with no file at all an identity is created and returned at once.
      assert {:answered, created} = load_within(data_path("no-file"), 1_000)
      assert well_formed?(created)

      dangling_path = data_path("dangling")
      File.mkdir_p!(dangling_path)
      identity_file = Path.join(dangling_path, "identity.json")
      :ok = File.ln_s(Path.join(dangling_path, "missing-target.json"), identity_file)

      # Control: the link exists and points at nothing.
      assert {:ok, %File.Stat{type: :symlink}} = File.lstat(identity_file)
      assert File.read(identity_file) == {:error, :enoent}

      first = load_within(dangling_path, 1_000)

      assert match?({:answered, _identity}, first),
             "Identity.load/1 did not return within one second for an identity.json that " <>
               "is a dangling link (got #{inspect(first)})"

      {:answered, identity} = first
      assert well_formed?(identity)
      assert load_within(dangling_path, 1_000) == first
    end

    # `Identity.decode/1` accepts any three strings, so a hand-edited or damaged file with
    # the right keys is handed to the HAP server as its device ID, setup ID, and pairing
    # code. A file that is not JSON is already treated as unusable; this is the same case.
    test "an identity file whose values are not an identity is treated as unusable" do
      good = %{
        "identifier" => "02:AB:CD:EF:01:23",
        "setup_id" => "A1B2",
        "pairing_code" => "482-91-637"
      }

      # Control: a well-formed file is the identity.
      assert Identity.load(identity_file!("well-formed", Jason.encode!(good))) == %{
               identifier: "02:AB:CD:EF:01:23",
               setup_id: "A1B2",
               pairing_code: "482-91-637"
             }

      # Control: a file that is not JSON is unusable, and the answer is still an identity.
      assert well_formed?(Identity.load(identity_file!("not-json", ~s({"identifier": "02:AB))))

      passed_through =
        for {label, values} <- [
              {"pairing code", %{good | "pairing_code" => "not-a-code"}},
              {"device ID", %{good | "identifier" => "x"}},
              {"setup ID", %{good | "setup_id" => "five5"}},
              {"empty strings", %{"identifier" => "", "setup_id" => "", "pairing_code" => ""}}
            ],
            identity = Identity.load(identity_file!("junk", Jason.encode!(values))),
            not well_formed?(identity) do
          {label, identity}
        end

      assert passed_through == [],
             "identity files with values that are not a device ID, setup ID, or pairing " <>
               "code were used as the identity: #{inspect(passed_through)}"
    end
  end

  # -- BH-PIC-8 --------------------------------------------------------------------------

  describe "BH-PIC-8: a Pico button that has current targets uses them" do
    setup do
      previous_executor = Application.get_env(:hueworks, :control_executor_enabled)
      Application.put_env(:hueworks, :control_executor_enabled, false)

      on_exit(fn ->
        restore_app_env(:hueworks, :control_executor_enabled, previous_executor)
      end)

      area = Repo.insert!(%Area{name: "Den"})

      bridge =
        insert_bridge!(%{
          type: :caseta,
          name: "Caseta",
          host: "192.0.2.50",
          credentials: %{
            "cert_path" => "/credentials/caseta.crt",
            "key_path" => "/credentials/caseta.key",
            "cacert_path" => "/credentials/caseta-ca.crt"
          },
          enabled: true,
          import_complete: true
        })

      device =
        Repo.insert!(%PicoDevice{
          bridge_id: bridge.id,
          area_id: area.id,
          source_id: "device-1",
          name: "Den Pico",
          hardware_profile: "5_button",
          metadata: %{}
        })

      old_lamp = insert_light!(bridge, area, "Old Preset Lamp")
      new_lamp = insert_light!(bridge, area, "Control Group Lamp")

      {:ok, device} =
        Picos.save_control_group(device, %{
          "name" => "Lamps",
          "group_ids" => [],
          "light_ids" => [new_lamp.id]
        })

      [%{"id" => group_id}] = Picos.control_groups(device)

      # The three shapes a stored binding can have. "Both" is what a re-bind from the
      # five-button preset to a control group left behind before BH-PIC-3 was fixed: the
      # new targets beside the old light list.
      shapes = %{
        legacy: %ActionConfig{light_ids: [old_lamp.id]},
        current: %ActionConfig{target_kind: :control_groups, target_ids: [group_id]},
        both: %ActionConfig{
          target_kind: :control_groups,
          target_ids: [group_id],
          light_ids: [old_lamp.id]
        }
      }

      {:ok,
       bridge: bridge, device: device, old_lamp: old_lamp, new_lamp: new_lamp, shapes: shapes}
    end

    # `Picos.Actions.action_light_ids/2` tries the legacy `light_ids` clause first, so a row
    # that holds both drives the old preset's lights while the Pico page describes the
    # button by its control group. BH-PIC-3 stops new rows from getting this shape and
    # repairs none that already have it.
    test "an on button with control-group targets and a leftover light list switches the control group",
         ctx do
      legacy = insert_button!(ctx.device, 1, "turn_on", ctx.shapes.legacy)
      current = insert_button!(ctx.device, 2, "turn_on", ctx.shapes.current)
      both = insert_button!(ctx.device, 3, "turn_on", ctx.shapes.both)

      # Control: the row under test holds the new targets and the old light list.
      stored = PicoButton.action_config_struct(Repo.get!(PicoButton, both.id))
      assert stored.target_kind == :control_groups
      assert stored.light_ids == [ctx.old_lamp.id]

      # Control: a button with only the legacy list still switches its lights.
      assert press(ctx, legacy) == %{old_lamp: :on, new_lamp: nil}

      # Control: a button with only control-group targets switches the group's lights.
      assert press(ctx, current) == %{old_lamp: nil, new_lamp: :on}

      switched = press(ctx, both)

      assert switched == %{old_lamp: nil, new_lamp: :on},
             "a button bound to the control group that also still stores a legacy light " <>
               "list switched #{inspect(switched)} (desired power per lamp after the press)"
    end

    # The toggle reads "is anything on" from the same wrong list, so it also sends the wrong
    # direction: the control group's lamp is on, the old preset lamp is off, and the press
    # switches the old lamp on.
    test "a toggle with control-group targets and a leftover light list reads and switches the control group",
         ctx do
      current = insert_button!(ctx.device, 1, "toggle_any_on", ctx.shapes.current)
      both = insert_button!(ctx.device, 2, "toggle_any_on", ctx.shapes.both)

      # Control: a toggle with only control-group targets switches the lit group lamp off.
      assert press(ctx, current, %{new_lamp: :on}) == %{old_lamp: nil, new_lamp: :off}

      switched = press(ctx, both, %{new_lamp: :on})

      assert switched == %{old_lamp: nil, new_lamp: :off},
             "with the control group's lamp on, a toggle that also still stores a legacy " <>
               "light list left #{inspect(switched)} (desired power per lamp after the press)"
    end
  end

  # -- helpers ---------------------------------------------------------------------------

  defp data_path(label) do
    path =
      Path.join(
        System.tmp_dir!(),
        "hueworks-audit-homekit-#{label}-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf(path) end)
    path
  end

  # A pairing store that holds one controller pairing, as an install paired before
  # identities were stored has.
  defp paired_store!(path) do
    {:ok, db} = CubDB.start_link(path)
    :ok = CubDB.put(db, :pairings, %{"controller-1" => %{}})
    :ok = CubDB.stop(db)
    path
  end

  # A pairing store that exists and holds no pairing, as HAP leaves on a fresh install.
  defp empty_store!(path) do
    {:ok, db} = CubDB.start_link(path)
    :ok = CubDB.stop(db)
    path
  end

  defp identity_file!(label, contents) do
    path = data_path(label)
    File.mkdir_p!(path)
    File.write!(Path.join(path, "identity.json"), contents)
    path
  end

  # The shapes `Identity` generates and derives: a MAC-style device ID, a four-character
  # setup ID, and an `XXX-XX-XXX` pairing code.
  defp well_formed?(%{identifier: identifier, setup_id: setup_id, pairing_code: code})
       when is_binary(identifier) and is_binary(setup_id) and is_binary(code) do
    identifier =~ ~r/\A([0-9A-F]{2}:){5}[0-9A-F]{2}\z/ and
      setup_id =~ ~r/\A[0-9A-Z]{4}\z/ and
      code =~ ~r/\A\d{3}-\d{2}-\d{3}\z/
  end

  defp well_formed?(_other), do: false

  # Runs `Identity.load/1` in its own process so a call that never returns can be stopped.
  defp load_within(path, timeout_ms) do
    task = Task.async(fn -> Identity.load(path) end)

    case Task.yield(task, timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, identity} -> {:answered, identity}
      nil -> :no_answer
      {:exit, reason} -> {:exited, reason}
    end
  end

  defp insert_light!(bridge, area, name) do
    Repo.insert!(%Light{
      name: name,
      display_name: name,
      source: :caseta,
      source_id: "zone-#{System.unique_integer([:positive])}",
      bridge_id: bridge.id,
      area_id: area.id,
      enabled: true
    })
  end

  # Written as the row is stored, without the changeset, so the "both" shape survives.
  defp insert_button!(device, number, action_type, %ActionConfig{} = config) do
    Repo.insert!(%PicoButton{
      pico_device_id: device.id,
      source_id: "button-#{number}",
      button_number: number + 1,
      slot_index: number - 1,
      action_type: action_type,
      action_config: %{config | area_id: device.area_id}
    })
  end

  # Presses `button` with both lamps reported off (or as `lit` says) and no desired state,
  # and returns the desired power each lamp has afterwards.
  defp press(ctx, button, lit \\ %{}) do
    for {name, lamp} <- [old_lamp: ctx.old_lamp, new_lamp: ctx.new_lamp] do
      :ets.delete(:hueworks_desired_state, {:light, lamp.id})
      power = Map.get(lit, name, :off)
      State.put(:light, lamp.id, %{power: power})
      if power == :on, do: DesiredState.put(:light, lamp.id, %{power: :on})
    end

    assert :handled = Picos.handle_button_press(ctx.bridge.id, button.source_id)

    for {name, lamp} <- [old_lamp: ctx.old_lamp, new_lamp: ctx.new_lamp], into: %{} do
      desired = DesiredState.get(:light, lamp.id)
      {name, desired && desired[:power]}
    end
  end
end
