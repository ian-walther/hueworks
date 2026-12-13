defmodule Hueworks.ExtendedWarmProfilesTest do
  use Hueworks.DataCase, async: false

  import Hueworks.ExtendedWarmFixtures

  alias Hueworks.Control.{DesiredState, Executor}
  alias Hueworks.{DomainEvents, ExtendedWarmProfiles, Groups, Kelvin, Lights}
  alias Hueworks.Kelvin.ExtendedWarm
  alias Hueworks.Schemas.{Area, ExtendedWarmProfile, Group, GroupLight, Light}

  defp capture_dispatch(_) do
    {:ok, actions} = start_supervised({Agent, fn -> [] end})
    server = {:global, {:extended_warm_profiles_executor, self()}}

    {:ok, _pid} =
      start_supervised(
        {Executor,
         name: server,
         dispatch_fun: fn action -> Agent.update(actions, &(&1 ++ [action])) end,
         bridge_rate_fun: fn _ -> 10 end}
      )

    original_enabled = Application.get_env(:hueworks, :control_executor_enabled)
    original_server = Application.get_env(:hueworks, :control_executor_server)
    Application.put_env(:hueworks, :control_executor_enabled, true)
    Application.put_env(:hueworks, :control_executor_server, server)

    on_exit(fn ->
      restore_app_env(:hueworks, :control_executor_enabled, original_enabled)
      restore_app_env(:hueworks, :control_executor_server, original_server)
    end)

    Phoenix.PubSub.subscribe(Hueworks.PubSub, DomainEvents.topic())

    {:ok, actions: actions, server: server}
  end

  describe "validation" do
    test "a named default profile is valid" do
      changeset =
        ExtendedWarmProfile.changeset(
          %ExtendedWarmProfile{},
          warm_profile_attrs()
        )

      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, :name) == "Warm 2000-2700K"
    end

    test "rejects bands, colors, and bends that would not describe an invertible warm curve" do
      errors = fn attrs ->
        %ExtendedWarmProfile{}
        |> ExtendedWarmProfile.changeset(Map.merge(warm_profile_attrs(), attrs))
        |> errors_on()
      end

      assert %{name: ["can't be blank"]} = errors.(%{name: "   "})
      assert %{min_kelvin: [_]} = errors.(%{min_kelvin: 900})

      assert %{crossover_kelvin: ["must be at least 100K above the warmest Kelvin"]} =
               errors.(%{crossover_kelvin: 2050})

      assert %{crossover_kelvin: [_]} = errors.(%{crossover_kelvin: 7000})
      assert %{warm_x: [_]} = errors.(%{warm_x: 1.2})
      assert %{crossover_y: ["must keep x + y below 1"]} = errors.(%{crossover_y: 0.6})

      assert %{crossover_x: ["must be at least 0.01 below the warm-end x"]} =
               errors.(%{crossover_x: 0.5})

      assert %{bend: [_]} = errors.(%{bend: 0.08})
      assert errors.(%{bend: -0.05}) == %{}
    end

    test "extreme numeric input never crashes a live preview" do
      params = warm_profile_attrs()

      for invalid <- [
            %{warm_x: 1.0e308, warm_y: 1.0e308},
            %{warm_x: 1.0e308, crossover_x: -1.0e308}
          ] do
        refute ExtendedWarmProfile.changeset(%ExtendedWarmProfile{}, Map.merge(params, invalid)).valid?
      end

      assert ExtendedWarmProfile.changeset(%ExtendedWarmProfile{}, %{params | bend: 1.0e-312}).valid?
    end

    test "validation rejects a curve whose bend crosses below y zero between valid endpoints" do
      attrs =
        warm_profile_attrs()
        |> Map.merge(%{
          warm_x: 0.5,
          warm_y: 0.01,
          crossover_x: 0.4,
          crossover_y: 0.01,
          bend: -0.05
        })

      {_x, y} = ExtendedWarm.xy(attrs, 2350)
      assert y < 0

      changeset = ExtendedWarmProfile.changeset(%ExtendedWarmProfile{}, attrs)
      refute changeset.valid?
      assert errors_on(changeset).bend == ["takes y to 0 or below inside the band"]
    end

    test "validation rejects a curve whose bend leaves the xy simplex between valid endpoints" do
      attrs =
        warm_profile_attrs()
        |> Map.merge(%{
          warm_x: 0.5,
          warm_y: 0.49,
          crossover_x: 0.4,
          crossover_y: 0.59,
          bend: 0.05
        })

      {x, y} = ExtendedWarm.xy(attrs, 2350)
      assert x + y > 1

      changeset = ExtendedWarmProfile.changeset(%ExtendedWarmProfile{}, attrs)
      refute changeset.valid?
      assert errors_on(changeset).bend == ["takes x + y to 1 or above inside the band"]
    end

    test "validation finds curve extremes away from the middle of the band" do
      # The midpoint stays valid; the dip below y = 0 sits 80% of the way along.
      low = %{warm_x: 0.5, warm_y: 0.05, crossover_x: 0.4, crossover_y: 0.002, bend: -0.02}
      # The midpoint stays valid; x + y peaks above 1 a fifth of the way along.
      high = %{warm_x: 0.52, warm_y: 0.475, crossover_x: 0.45, crossover_y: 0.425, bend: 0.05}

      for {curve, error} <- [
            {low, "takes y to 0 or below inside the band"},
            {high, "takes x + y to 1 or above inside the band"}
          ] do
        attrs = Map.merge(warm_profile_attrs(), curve)
        {x, y} = ExtendedWarm.xy(attrs, 2350)
        assert y > 0 and x + y < 1

        assert errors_on(ExtendedWarmProfile.changeset(%ExtendedWarmProfile{}, attrs)).bend == [
                 error
               ]
      end
    end

    test "curve bounds agree with dense sampling" do
      curves = [
        ExtendedWarm.defaults(),
        %{warm_x: 0.5, warm_y: 0.05, crossover_x: 0.4, crossover_y: 0.002, bend: -0.02},
        %{warm_x: 0.52, warm_y: 0.475, crossover_x: 0.45, crossover_y: 0.425, bend: 0.05},
        %{warm_x: 0.51, warm_y: 0.42, crossover_x: 0.46, crossover_y: 0.41, bend: 0.0}
      ]

      for curve <- curves do
        sampled =
          for step <- 0..10_000 do
            u = step / 10_000

            {curve.warm_x + (curve.crossover_x - curve.warm_x) * u,
             curve.warm_y + (curve.crossover_y - curve.warm_y) * u + 4 * curve.bend * u * (1 - u)}
          end

        bounds = ExtendedWarm.bounds(curve)
        assert_in_delta bounds.min_y, sampled |> Enum.map(&elem(&1, 1)) |> Enum.min(), 1.0e-6

        assert_in_delta bounds.max_sum,
                        sampled |> Enum.map(fn {x, y} -> x + y end) |> Enum.max(),
                        1.0e-6
      end
    end

    test "validation accounts for six-decimal rounding of emitted colors" do
      base = warm_profile_attrs()

      tiny_x = %{base | crossover_x: 3.0e-7}
      assert {rounded_x, _} = ExtendedWarm.xy(tiny_x, tiny_x.crossover_kelvin)
      assert rounded_x == 0.0
      refute ExtendedWarmProfile.changeset(%ExtendedWarmProfile{}, tiny_x).valid?

      # Positive everywhere, but emitted y rounds to zero.
      rounds_to_zero =
        Map.merge(base, %{
          warm_x: 0.5,
          warm_y: 3.0e-7,
          crossover_x: 0.4,
          crossover_y: 3.0e-7,
          bend: 0.0
        })

      assert {_x, rounded_y} = ExtendedWarm.xy(rounds_to_zero, 2000)
      assert rounded_y == 0.0

      assert errors_on(ExtendedWarmProfile.changeset(%ExtendedWarmProfile{}, rounds_to_zero)).bend ==
               ["takes y to 0 or below inside the band"]

      # Below 1 everywhere, but the emitted coordinates sum to 1.
      rounds_to_one =
        Map.merge(base, %{
          warm_x: 0.5,
          warm_y: 0.4999996,
          crossover_x: 0.4,
          crossover_y: 0.4,
          bend: 0.0
        })

      assert {x, y} = ExtendedWarm.xy(rounds_to_one, 2000)
      assert x + y >= 1

      assert errors_on(ExtendedWarmProfile.changeset(%ExtendedWarmProfile{}, rounds_to_one)).bend ==
               ["takes x + y to 1 or above inside the band"]
    end

    test "every emitted color of a valid near-boundary curve stays inside the bounds" do
      base = warm_profile_attrs()

      curves = [
        base,
        Map.merge(base, %{
          warm_x: 0.5,
          warm_y: 4.0e-6,
          crossover_x: 0.4,
          crossover_y: 4.0e-6,
          bend: 0.0
        }),
        Map.merge(base, %{
          warm_x: 0.5,
          warm_y: 0.4999985,
          crossover_x: 0.4,
          crossover_y: 0.4,
          bend: 0.0
        }),
        Map.merge(base, %{
          warm_x: 0.5,
          warm_y: 0.02,
          crossover_x: 0.4,
          crossover_y: 0.002,
          bend: -0.005
        })
      ]

      for curve <- curves do
        assert ExtendedWarmProfile.changeset(%ExtendedWarmProfile{}, curve).valid?

        for kelvin <- 2000..2700 do
          {x, y} = ExtendedWarm.xy(curve, kelvin)

          assert x > 0 and y > 0 and x + y < 1,
                 "#{inspect(curve)} emits #{inspect({x, y})} at #{kelvin}K"
        end
      end
    end

    test "names are unique" do
      insert_warm_profile!()

      assert {:error, changeset} =
               ExtendedWarmProfiles.create_profile(warm_profile_attrs())

      assert "has already been taken" in errors_on(changeset).name
    end

    test "curve parameters round-trip through the database exactly" do
      original = insert_warm_profile!()
      {:ok, flat} = ExtendedWarmProfiles.duplicate_profile(original.id)
      {:ok, _flat} = ExtendedWarmProfiles.update_profile(flat, %{bend: 0})

      reloaded = ExtendedWarmProfiles.get_profile(original.id)

      assert Map.take(reloaded, Map.keys(ExtendedWarm.defaults())) ==
               ExtendedWarm.defaults()

      flat = ExtendedWarmProfiles.get_profile(flat.id)
      assert flat.bend === 0.0
      assert {x, y} = ExtendedWarm.xy(flat, 2350)
      assert is_float(x) and is_float(y)
    end
  end

  describe "profiles and assignments" do
    test "concurrent drafts cannot merge into an invalid curve, even within one second" do
      profile = insert_warm_profile!()
      assert {:ok, saved} = ExtendedWarmProfiles.update_profile(profile, %{min_kelvin: 2500})

      assert {:error, :stale} =
               ExtendedWarmProfiles.update_profile(profile, %{crossover_kelvin: 2500})

      assert Repo.reload!(profile) == saved
      assert {:ok, _} = ExtendedWarmProfiles.delete_profile(saved.id)
      assert {:error, :stale} = ExtendedWarmProfiles.update_profile(saved, %{bend: 0.01})
    end

    test "a pending outer transaction cannot leak calibration work if it rolls back" do
      profile = insert_warm_profile!()
      %{bridge: bridge, area: area} = z2m_area()
      light = insert_light(area, bridge, "Strip", profile)
      Phoenix.PubSub.subscribe(Hueworks.PubSub, DomainEvents.topic())

      assert {:error, :discard} =
               Repo.transaction(fn ->
                 assert {:error, :nested_settings_transaction} =
                          ExtendedWarmProfiles.update_profile(profile, %{bend: 0.03})

                 assert {:error, :nested_settings_transaction} =
                          Lights.update_settings(light, %{actual_min_kelvin: 2800})

                 Repo.rollback(:discard)
               end)

      refute_received {:bridge_calibration_changed, _}
    end

    test "a reviewed device changing its native range makes the preview stale" do
      profile = insert_warm_profile!()
      %{bridge: bridge, area: area} = z2m_area()
      light = insert_light(area, bridge, "Strip", profile)
      reviewed = ExtendedWarmProfiles.assignments(profile.id)
      {:ok, _} = Lights.update_settings(light, %{actual_min_kelvin: 2900})

      assert {:error, :stale} =
               ExtendedWarmProfiles.update_profile(profile, %{bend: 0.02}, reviewed)

      assert Repo.reload!(profile).bend == profile.bend
    end

    test "a preview respects device bounds found only in capability metadata" do
      profile = insert_warm_profile!()
      %{bridge: bridge, area: area} = z2m_area()
      light = insert_light(area, bridge, "Strip", profile)
      reviewed = ExtendedWarmProfiles.assignments(profile.id)
      meta = %{"capabilities" => %{"control" => %{"ct" => %{"min" => 153, "max" => 333}}}}

      light
      |> change(reported_min_kelvin: nil, reported_max_kelvin: nil, metadata: meta)
      |> Repo.update!()

      assert [assigned] = ExtendedWarmProfiles.assignments(profile.id).lights
      assert Kelvin.native_range(assigned) == {3003, 6536}

      assert {:error, :stale} =
               ExtendedWarmProfiles.update_profile(profile, %{bend: 0.02}, reviewed)
    end

    test "partial calibration respects the reported range and validates the other bound" do
      %{bridge: bridge, area: area} = z2m_area()
      light = insert_light(area, bridge, "Strip", nil)
      light = light |> Ecto.Changeset.change(reported_min_kelvin: 3000) |> Repo.update!()
      assert {:ok, calibrated} = Lights.update_settings(light, %{actual_min_kelvin: 2700})
      reported = Hueworks.Kelvin.map_for_control(calibrated, 2800)
      assert reported >= 3000
      assert_in_delta Hueworks.Kelvin.map_from_event(calibrated, reported), 2800, 1

      assert {:error, _} =
               Lights.update_settings(calibrated, %{
                 actual_min_kelvin: nil,
                 actual_max_kelvin: 2800
               })
    end

    test "capability loss suspends simulation without erasing an assignment" do
      %{bridge: bridge, area: area} = z2m_area()
      profile = insert_warm_profile!()
      light = insert_light(area, bridge, "Strip", profile)

      for loss <- [%{supports_color: false}, %{supports_temp: false}] do
        assert {:ok, changed} = light |> Light.changeset(loss) |> Repo.update()
        assert changed.extended_warm_profile_id == profile.id
        refute Hueworks.Kelvin.extended_range(Repo.preload(changed, :extended_warm_profile))
        assert {:ok, cleared} = Lights.update_settings(changed, %{extended_warm_profile_id: nil})

        assert {:error, _} =
                 Lights.update_settings(cleared, %{extended_warm_profile_id: profile.id})

        Repo.update!(
          Ecto.Changeset.change(cleared,
            supports_color: true,
            supports_temp: true,
            extended_warm_profile_id: profile.id
          )
        )
      end
    end

    test "new profiles start with default colors and a blank name" do
      attrs = ExtendedWarmProfiles.new_profile_attrs()

      assert attrs.name == ""

      assert Map.drop(attrs, [:name]) ==
               Map.drop(warm_profile_attrs(), [:name])
    end

    test "lists profiles with the lights and groups using them" do
      %{bridge: bridge, area: area} = z2m_area()
      profile = insert_warm_profile!()
      unused = insert_warm_profile!(1800, 2700)

      light = insert_light(area, bridge, "Strip", profile)
      group = insert_group(area, bridge, "Strips", profile)

      entries = ExtendedWarmProfiles.list_profiles_with_assignments()
      by_id = Map.new(entries, &{&1.profile.id, &1})

      assert Enum.map(by_id[profile.id].lights, & &1.id) == [light.id]
      assert Enum.map(by_id[profile.id].groups, & &1.id) == [group.id]
      assert by_id[unused.id].lights == [] and by_id[unused.id].groups == []
    end

    test "the list batches assignments regardless of the number of profiles" do
      %{area: area, bridge: bridge} = z2m_area()

      for min <- 1800..1810 do
        profile = insert_warm_profile!(min, 2700)
        insert_light(area, bridge, "Light #{min}", profile)
        insert_group(area, bridge, "Group #{min}", profile)
      end

      ref = make_ref()

      :ok =
        :telemetry.attach(
          ref,
          Repo.config()[:telemetry_prefix] ++ [:query],
          &__MODULE__.count_query/4,
          {self(), ref}
        )

      on_exit(fn -> :telemetry.detach(ref) end)

      assert length(ExtendedWarmProfiles.list_profiles_with_assignments()) == 11
      for _ <- 1..3, do: assert_received(^ref)
      refute_received ^ref
    end

    test "duplicate copies every parameter under a unique name" do
      profile = insert_warm_profile!()

      {:ok, tuned} =
        ExtendedWarmProfiles.update_profile(profile, %{name: "Kitchen strips", bend: 0.01})

      assert {:ok, first} = ExtendedWarmProfiles.duplicate_profile(tuned.id)
      assert {:ok, second} = ExtendedWarmProfiles.duplicate_profile(tuned.id)

      assert first.name == "Kitchen strips Copy"
      assert second.name == "Kitchen strips Copy 2"
      assert ExtendedWarmProfile.encoding(first) == ExtendedWarmProfile.encoding(tuned)
      assert ExtendedWarmProfiles.assignments(first.id) == %{lights: [], groups: []}
    end

    test "duplicating a long name stays within the name limit" do
      {:ok, profile} =
        ExtendedWarmProfiles.create_profile(
          Map.put(warm_profile_attrs(), :name, String.duplicate("x", 60))
        )

      assert {:ok, copy} = ExtendedWarmProfiles.duplicate_profile(profile.id)
      assert String.length(copy.name) == 60
      assert String.ends_with?(copy.name, " Copy")
    end

    test "deletion is refused while lights or groups use the profile" do
      %{bridge: bridge, area: area} = z2m_area()
      profile = insert_warm_profile!()
      light = insert_light(area, bridge, "Strip", profile)
      group = insert_group(area, bridge, "Strips", profile)

      assert ExtendedWarmProfiles.delete_profile(profile.id) == {:error, :in_use}

      {:ok, _light} = Lights.update_settings(light, %{extended_warm_profile_id: nil})
      assert ExtendedWarmProfiles.delete_profile(profile.id) == {:error, :in_use}

      {:ok, _group} = Groups.update_settings(group, %{extended_warm_profile_id: nil})
      assert {:ok, _deleted} = ExtendedWarmProfiles.delete_profile(profile.id)
      assert ExtendedWarmProfiles.get_profile(profile.id) == nil
    end

    test "the database also refuses to delete a profile in use" do
      %{bridge: bridge, area: area} = z2m_area()
      profile = insert_warm_profile!()
      insert_light(area, bridge, "Strip", profile)

      assert_raise Ecto.ConstraintError, fn -> Repo.delete(profile) end
    end

    test "assignment requires an existing profile on an HA or Z2M entity" do
      %{bridge: bridge, area: area} = z2m_area()
      profile = insert_warm_profile!()
      light = insert_light(area, bridge, "Strip", profile)
      group = insert_group(area, bridge, "Strips", profile)

      for {context, entity} <- [{Lights, light}, {Groups, group}],
          {id, message} <- [{-1, "does not exist"}, {"invalid", "is invalid"}] do
        assert {:error, %Ecto.Changeset{} = changeset} =
                 context.update_settings(entity, %{extended_warm_profile_id: id})

        assert message in errors_on(changeset).extended_warm_profile_id
        assert Repo.reload!(entity).extended_warm_profile_id == profile.id
      end

      hue_bridge =
        insert_bridge!(%{type: :hue, name: "Hue", host: "hue-profiles", credentials: %{}})

      hue_light =
        Repo.insert!(%Light{name: "Bulb", source: :hue, source_id: "1", bridge_id: hue_bridge.id})

      assert {:error, changeset} =
               Lights.update_settings(hue_light, %{extended_warm_profile_id: profile.id})

      assert "only supported for HA and Z2M entities" in errors_on(changeset).extended_warm_profile_id
    end

    test "updates that do not mention the profile keep the assignment" do
      %{bridge: bridge, area: area} = z2m_area()
      profile = insert_warm_profile!()
      light = insert_light(area, bridge, "Strip", profile)
      group = insert_group(area, bridge, "Strips", profile)

      {:ok, light} = Lights.update_settings(light, %{display_name: "Counter strip"})
      {:ok, group} = Groups.update_settings(group, %{display_name: "Counter strips"})

      assert light.extended_warm_profile_id == profile.id
      assert light.extended_warm_profile.id == profile.id
      assert group.extended_warm_profile_id == profile.id
    end

    test "a reassigned light reloads its new profile" do
      %{bridge: bridge, area: area} = z2m_area()
      original = insert_warm_profile!()
      wider = insert_warm_profile!(1800, 2700)

      light =
        area |> insert_light(bridge, "Strip", original) |> Repo.preload(:extended_warm_profile)

      {:ok, light} = Lights.update_settings(light, %{extended_warm_profile_id: "#{wider.id}"})

      assert Kelvin.extended_range(light) == {1800, 2700}
    end
  end

  describe "editing a shared profile" do
    setup :capture_dispatch

    test "re-sends only lights whose current command changed and refreshes their bridge",
         %{actions: actions, server: server} do
      %{bridge: bridge, area: area} = z2m_area()
      profile = insert_warm_profile!()

      in_band = insert_light(area, bridge, "In band", profile)
      native = insert_light(area, bridge, "Native", profile)
      off = insert_light(area, bridge, "Off", profile)
      insert_light(area, bridge, "Unassigned", nil)

      DesiredState.put(:light, in_band.id, %{power: :on, brightness: 40, kelvin: 2600})
      DesiredState.put(:light, native.id, %{power: :on, brightness: 40, kelvin: 3500})
      DesiredState.put(:light, off.id, %{power: :off})

      assert {:ok, _updated} =
               ExtendedWarmProfiles.update_profile(profile, %{
                 crossover_x: 0.462,
                 crossover_y: 0.418
               })

      assert_receive {:bridge_calibration_changed, bridge_id}
      assert bridge_id == bridge.id
      refute_receive {:bridge_calibration_changed, _}

      drain(server)

      assert [%{type: :light, id: id, desired: desired}] = Agent.get(actions, & &1)
      assert id == in_band.id
      assert desired == %{power: :on, brightness: 40, kelvin: 2600}
      assert DesiredState.get(:light, in_band.id) == desired
    end

    test "renaming changes nothing that is sent or read", %{actions: actions, server: server} do
      %{bridge: bridge, area: area} = z2m_area()
      profile = insert_warm_profile!()
      light = insert_light(area, bridge, "Strip", profile)
      DesiredState.put(:light, light.id, %{power: :on, kelvin: 2400})

      assert {:ok, _updated} = ExtendedWarmProfiles.update_profile(profile, %{name: "Kitchen"})

      refute_receive {:bridge_calibration_changed, _}
      drain(server)
      assert Agent.get(actions, & &1) == []
    end

    test "assigning a profile re-sends a light that is on inside the new band",
         %{actions: actions, server: server} do
      %{bridge: bridge, area: area} = z2m_area()
      profile = insert_warm_profile!()
      light = insert_light(area, bridge, "Strip", nil)
      DesiredState.put(:light, light.id, %{power: :on, kelvin: 2400})

      {:ok, _light} = Lights.update_settings(light, %{extended_warm_profile_id: profile.id})

      assert_receive {:bridge_calibration_changed, _bridge_id}
      drain(server)
      assert [%{type: :light, desired: %{kelvin: 2400}}] = Agent.get(actions, & &1)
    end

    test "assigning a group refreshes its bridge without re-sending member lights",
         %{actions: actions, server: server} do
      %{bridge: bridge, area: area} = z2m_area()
      profile = insert_warm_profile!()
      light = insert_light(area, bridge, "Strip", profile)
      group = insert_group(area, bridge, "Strips", nil)
      Repo.insert!(%GroupLight{group_id: group.id, light_id: light.id})
      DesiredState.put(:light, light.id, %{power: :on, kelvin: 2400})

      {:ok, _group} = Groups.update_settings(group, %{extended_warm_profile_id: profile.id})

      assert_receive {:bridge_calibration_changed, _bridge_id}
      drain(server)
      assert Agent.get(actions, & &1) == []
    end
  end

  def count_query(_event, _metrics, _query, {pid, ref}) do
    if self() == pid, do: send(pid, ref)
  end

  defp z2m_area do
    %{
      area: Repo.insert!(%Area{name: "Kitchen #{System.unique_integer([:positive])}"}),
      bridge:
        insert_bridge!(%{
          type: :z2m,
          name: "Z2M",
          host: "z2m-#{System.unique_integer([:positive])}",
          credentials: %{"base_topic" => "zigbee2mqtt", "broker_port" => 1883}
        })
    }
  end

  defp insert_light(area, bridge, name, profile) do
    Repo.insert!(%Light{
      name: name,
      display_name: name,
      source: :z2m,
      source_id: "#{name}-#{System.unique_integer([:positive])}",
      bridge_id: bridge.id,
      area_id: area.id,
      supports_temp: true,
      supports_color: true,
      reported_min_kelvin: 2000,
      reported_max_kelvin: 6500,
      extended_warm_profile_id: profile && profile.id
    })
  end

  defp insert_group(area, bridge, name, profile) do
    Repo.insert!(%Group{
      name: name,
      display_name: name,
      source: :z2m,
      source_id: "#{name}-#{System.unique_integer([:positive])}",
      bridge_id: bridge.id,
      area_id: area.id,
      supports_temp: true,
      supports_color: true,
      extended_warm_profile_id: profile && profile.id
    })
  end

  defp drain(server, attempts \\ 5)
  defp drain(server, 0), do: flunk("Pending commands: #{inspect(Executor.stats(server).queues)}")

  defp drain(server, attempts) do
    if server
       |> Executor.stats()
       |> Map.fetch!(:queues)
       |> Map.values()
       |> Enum.all?(&(&1 == 0)) do
      :ok
    else
      Executor.tick(server, force: true)
      drain(server, attempts - 1)
    end
  end

  defp errors_on(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {message, opts} ->
      Regex.replace(~r"%{(\w+)}", message, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end
end
