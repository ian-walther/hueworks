defmodule Hueworks.ImportReimportBugHuntTest do
  @moduledoc """
  Failing reproductions for the IMP-A2 bug-hunt chunk (manual reimport, destructive
  resolutions, bridge lifecycle). Each test is named for the correct behavior and is
  excluded by default; run with `mix test <this file> --include bug_hunt`.

  Every reimport test drives the same sequence the reimport LiveView runs:
  NormalizeFromDb -> ReimportPlan.build -> ReimportReview.build -> Import.apply_review.
  """

  use Hueworks.DataCase, async: false

  alias Hueworks.{Bridges, Import}

  alias Hueworks.Import.{
    DestructiveReview,
    NormalizeFromDb,
    Plan,
    ReimportPlan,
    ReimportReview,
    ReviewPlan
  }

  alias Hueworks.Schemas.{
    Area,
    Bridge,
    BridgeImport,
    Group,
    GroupLight,
    Light,
    LightState,
    PicoDevice,
    Scene,
    SceneComponent,
    SceneComponentLight
  }

  defmodule CastReceiver do
    use GenServer

    def start_link(opts) do
      GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))
    end

    @impl true
    def init(opts), do: {:ok, Keyword.fetch!(opts, :sink)}

    @impl true
    def handle_cast(message, sink) do
      send(sink, {:homekit_cast, message})
      {:noreply, sink}
    end
  end

  describe "imported group membership review" do
    test "overlapping groups require one copy of a bulb and release it only when both are declined" do
      bridge = bridge!(:hue, "10.77.0.3")
      one = hue_light("1", "uid-1")
      assert {:ok, _} = initial_import(bridge, normalized([one], []))

      incoming =
        normalized(
          [one, hue_light("2", "uid-2"), hue_light("3", "uid-3")],
          [hue_group("7", ["1", "2"]), hue_group("8", ["2"])]
        )

      ctx = review(bridge, incoming)
      assert {:ok, _} = apply_review(ctx)
      refute Repo.get_by(Light, bridge_id: bridge.id, source_id: "2")

      ctx = review(bridge, incoming)

      plan =
        ctx.plan
        |> ReviewPlan.put_entity_resolution(:groups, "7", "import")
        |> ReviewPlan.put_entity_resolution(:groups, "8", "import")

      assert {:ok, _} = apply_review(ctx, plan)
      assert member_source_ids(bridge, "7") == ["1", "2"]
      assert member_source_ids(bridge, "8") == ["2"]
      refute Repo.get_by!(Light, bridge_id: bridge.id, source_id: "2").enabled
      refute Repo.get_by(Light, bridge_id: bridge.id, source_id: "3")
    end

    test "a reused source ID blocks its group until an explicit identity decision" do
      bridge = bridge!(:hue, "10.77.0.4")
      group = hue_group("7", ["1"])
      assert {:ok, _} = initial_import(bridge, normalized([hue_light("1", "uid-1")], [group]))
      old = Repo.get_by!(Light, bridge_id: bridge.id, source_id: "1")

      incoming =
        normalized([hue_light("1", "replacement"), hue_light("2", "uid-2")], [
          group,
          hue_group("8", ["1"])
        ])

      ctx = review(bridge, incoming)
      assert item(ctx, :group, "7").membership_warning == %{unresolved_source_ids: ["1"]}

      assert {:ok, _} =
               apply_review(
                 ctx,
                 ReviewPlan.put_entity_resolution(ctx.plan, :lights, "2", "import")
               )

      assert Repo.get!(Light, old.id).external_id == "uid-1"
      assert Repo.get_by!(Light, bridge_id: bridge.id, source_id: "2")
      assert member_source_ids(bridge, "7") == []
      refute Repo.get_by(Group, bridge_id: bridge.id, source_id: "8")

      ctx = review(bridge, incoming)

      assert {:ok, _} =
               apply_review(
                 ctx,
                 ReviewPlan.put_entity_resolution(ctx.plan, :lights, "1", "same_entity")
               )

      assert member_source_ids(bridge, "7") == ["1"]
      assert Repo.get!(Light, old.id).external_id == "replacement"
    end

    test "an unresolvable group is skipped on import and explained in review" do
      ha = bridge!(:ha, "10.77.0.1")

      inventory =
        normalized(
          [ha_light("light.a", "uid-a"), ha_light("light.b", "uid-b")],
          [
            ha_group("light.inner", ["light.a"]),
            ha_group("light.outer", ["light.inner", "light.b"])
          ]
        )

      assert {:ok, _} = initial_import(ha, inventory)

      # The bridge is unchanged between the import and this reimport.
      ctx = review(ha, inventory)
      outer = item(ctx, :group, "light.outer")

      refute Repo.get_by(Group, bridge_id: ha.id, source_id: "light.outer")
      assert {:ok, _} = apply_review(ctx)
      refute Repo.get_by(Group, bridge_id: ha.id, source_id: "light.outer")
      assert member_source_ids(ha, "light.inner") == ["light.a"]

      assert outer.membership_warning == %{unresolved_source_ids: ["light.inner"]}
      refute Enum.any?(outer.changes, &(&1.field == :membership))
      assert ctx.review.summary.automatic_updates == 0
    end

    test "unchecking a required bulb imports it hidden even if a group shares its source ID" do
      hue = bridge!(:hue, "10.77.0.2")

      # Hue light IDs and group IDs are separate small-integer namespaces: light "3" and
      # group "3" are unrelated resources.
      inventory =
        normalized(
          [hue_light("1", "uid-1"), hue_light("2", "uid-2"), hue_light("3", "uid-3")],
          [hue_group("3", ["1", "2", "3"])]
        )

      assert {:ok, _} = initial_import(hue, inventory, &put_in(&1, [:lights, "3"], false))

      ctx = review(hue, inventory)
      group = item(ctx, :group, "3")

      refute Repo.get_by!(Light, bridge_id: hue.id, source_id: "3").enabled
      assert ctx.reimport.statuses.lights["3"] == :existing
      assert {:ok, _} = apply_review(ctx)
      assert member_source_ids(hue, "3") == ["1", "2", "3"]

      refute group.membership_warning
      refute Enum.any?(group.changes, &(&1.field == :membership))
    end
  end

  describe "source ID reused under a different stable key" do
    test "a default apply does not re-identify an existing light whose source ID now carries another stable key" do
      hue = bridge!(:hue, "10.77.1.1")

      assert {:ok, _} =
               initial_import(
                 hue,
                 normalized([hue_light("1", "hue-uid-1", "aa:bb:cc:00:00:01")], [])
               )

      ha = bridge!(:ha, "10.77.1.2")

      assert {:ok, _} =
               initial_import(ha, normalized([ha_light("light.kitchen", "wifi-uid-a")], []))

      existing = Repo.get_by!(Light, bridge_id: ha.id, source_id: "light.kitchen")

      # Controls: a visible, unlinked Home Assistant light with its own stable key.
      assert existing.external_id == "wifi-uid-a"
      assert existing.enabled
      assert is_nil(existing.canonical_light_id)

      # The entity_id is reused by a different device (a wrapper of the native Hue bulb).
      incoming =
        normalized([ha_light("light.kitchen", "hue-wrapper-uid-b", "aa:bb:cc:00:00:01")], [])

      ctx = review(ha, incoming)
      assert {:ok, _} = apply_review(ctx)

      assert Repo.get!(Light, existing.id).external_id == "wifi-uid-a"
    end

    test "choosing Import for a reused source ID does not rewrite a different existing light" do
      hue = bridge!(:hue, "10.77.1.3")
      assert {:ok, _} = initial_import(hue, normalized([hue_light("5", "uid-a")], []))
      existing = Repo.get_by!(Light, bridge_id: hue.id, source_id: "5")

      # Bulb "uid-a" was removed on the bridge and a new bulb took over light ID "5".
      ctx = review(hue, normalized([hue_light("5", "uid-b")], []))

      # Control: the default apply leaves the existing light alone.
      assert {:ok, _} = apply_review(ctx)
      assert Repo.get!(Light, existing.id).external_id == "uid-a"

      plan = ReviewPlan.put_entity_resolution(ctx.plan, "lights", "5", "import")
      _ = apply_review(ctx, plan)

      assert Repo.get!(Light, existing.id).external_id == "uid-a"
    end

    # Ian, 2026-11-29: the review asks. "Same light" keeps the row and its settings and
    # gives it the new hardware identity; nothing else rewrites it.
    test "choosing Same light for a reused source ID refreshes the existing light in place" do
      hue = bridge!(:hue, "10.77.1.4")
      assert {:ok, _} = initial_import(hue, normalized([hue_light("5", "uid-a")], []))

      existing =
        Light
        |> Repo.get_by!(bridge_id: hue.id, source_id: "5")
        |> Ecto.Changeset.change(display_name: "Reading Lamp")
        |> Repo.update!()

      ctx = review(hue, normalized([hue_light("5", "uid-b")], []))

      assert ctx.reimport.statuses.lights["5"] == :ambiguous_identity

      assert {"Same light", "same_entity"} in HueworksWeb.BridgeReimportLive.resolution_options(
               :ambiguous_identity
             )

      plan = ReviewPlan.put_entity_resolution(ctx.plan, "lights", "5", "same_entity")
      assert {:ok, _} = apply_review(ctx, plan)

      refreshed = Repo.get!(Light, existing.id)
      assert refreshed.external_id == "uid-b"
      assert refreshed.display_name == "Reading Lamp"
      assert Repo.aggregate(from(l in Light, where: l.bridge_id == ^hue.id), :count) == 1
    end
  end

  describe "fallback identity" do
    test "a light matched by its fallback source ID stays existing when the bridge starts reporting a stable key" do
      ha = bridge!(:ha, "10.77.2.1")
      assert {:ok, _} = initial_import(ha, normalized([ha_light("light.yaml", nil)], []))
      existing = Repo.get_by!(Light, bridge_id: ha.id, source_id: "light.yaml")

      # Controls: the stored identity is the entity_id fallback, and an unchanged
      # reimport recognizes the light.
      assert existing.external_id == "light.yaml"

      unchanged = review(ha, normalized([ha_light("light.yaml", nil)], []))
      assert unchanged.reimport.statuses.lights["light.yaml"] == :existing

      # Home Assistant now reports a registry unique_id for the same entity_id.
      ctx = review(ha, normalized([ha_light("light.yaml", "uid-new")], []))

      assert ctx.reimport.statuses.lights["light.yaml"] == :existing
      assert {:ok, _} = apply_review(ctx)
      assert Repo.get!(Light, existing.id).external_id == "uid-new"
    end
  end

  describe "review of identity drift" do
    test "a light renamed on the bridge is not also listed as removed" do
      ha = bridge!(:ha, "10.77.3.1")

      assert {:ok, _} =
               initial_import(ha, normalized([ha_light("light.old_name", "uid-1")], []))

      ctx = review(ha, normalized([ha_light("light.new_name", "uid-1")], []))

      # Controls: the plan matched the light by its stable key and will refresh the ID.
      assert ctx.reimport.statuses.lights == %{"light.new_name" => :existing}
      existing = item(ctx, :light, "light.new_name")
      assert Enum.any?(existing.changes, &(&1.field == :source_id))

      assert ctx.review.summary.removed == 0
      assert ctx.review.removed == []
    end
  end

  describe "hidden duplicates of deleted native entities" do
    test "deleting a native bridge deletes the hidden duplicates linked to its lights" do
      {hue, native, hidden} = native_light_with_hidden_duplicate("10.77.4.1", "10.77.4.2")

      assert {:ok, _} = Bridges.delete_bridge(Repo.get!(Bridge, hue.id))

      # Control: the native light went with its bridge.
      refute Repo.get(Light, native.id)

      assert Repo.get(Light, hidden.id) == nil
    end

    test "deleting a native bridge's entities deletes the hidden duplicates linked to them" do
      {hue, native, hidden} = native_light_with_hidden_duplicate("10.77.4.3", "10.77.4.4")

      assert {:ok, :ok} = Bridges.delete_entities(Repo.get!(Bridge, hue.id))

      # Control: the native light was deleted.
      refute Repo.get(Light, native.id)

      assert Repo.get(Light, hidden.id) == nil
    end
  end

  describe "bridge deletion and integrations" do
    test "reimport publishes a committed event; deleting a bridge still reloads HomeKit" do
      reimported = bridge!(:hue, "10.77.5.1")
      assert {:ok, _} = initial_import(reimported, normalized([hue_light("1", "uid-1")], []))

      deleted = bridge!(:hue, "10.77.5.2")
      assert {:ok, _} = initial_import(deleted, normalized([hue_light("1", "uid-2")], []))

      start_supervised!({CastReceiver, name: Hueworks.HomeKit.Bridge, sink: self()})

      Phoenix.PubSub.subscribe(Hueworks.PubSub, Hueworks.DomainEvents.topic())
      bridge_id = reimported.id
      ctx = review(reimported, normalized([], []))
      plan = ReviewPlan.put_entity_resolution(ctx.plan, "lights", "1", "delete")
      assert {:ok, _} = apply_review(ctx, plan)
      assert_receive {:bridge_import_applied, ^bridge_id}

      assert {:ok, _} = Bridges.delete_bridge(Repo.get!(Bridge, deleted.id))
      assert Repo.aggregate(from(l in Light, where: l.bridge_id == ^deleted.id), :count) == 0

      assert_receive {:homekit_cast, :reload}, 500
    end

    test "deleting a bridge's entities reloads HomeKit only when something was deleted" do
      hue = bridge!(:hue, "10.77.5.3")
      assert {:ok, _} = initial_import(hue, normalized([hue_light("1", "uid-3")], []))

      start_supervised!({CastReceiver, name: Hueworks.HomeKit.Bridge, sink: self()})

      assert {:ok, :ok} = Bridges.delete_entities(Repo.get!(Bridge, hue.id))
      assert_receive {:homekit_cast, :reload}, 500

      assert {:ok, :ok} = Bridges.delete_entities(Repo.get!(Bridge, hue.id))
      refute_receive {:homekit_cast, :reload}, 100
    end

    test "deleting an Area that has scenes reloads HomeKit" do
      start_supervised!({CastReceiver, name: Hueworks.HomeKit.Bridge, sink: self()})

      empty = Repo.insert!(%Area{name: "Empty"})
      assert {:ok, _} = Hueworks.Areas.delete_area(empty)
      refute_receive {:homekit_cast, :reload}, 100

      area = Repo.insert!(%Area{name: "Den"})
      Repo.insert!(%Scene{name: "Evening", area_id: area.id})
      assert {:ok, _} = Hueworks.Areas.delete_area(area)
      assert_receive {:homekit_cast, :reload}, 500
    end
  end

  describe "destructive resolution dependencies" do
    test "the destructive confirmation discloses Pico control groups that reference the light" do
      hue = bridge!(:hue, "10.77.6.1")
      assert {:ok, _} = initial_import(hue, normalized([hue_light("1", "uid-1")], []))
      light = Repo.get_by!(Light, bridge_id: hue.id, source_id: "1")

      area = Repo.insert!(%Area{name: "Den"})
      scene = Repo.insert!(%Scene{name: "Evening", area_id: area.id})
      light_state = Repo.insert!(%LightState{name: "Den State", type: :manual})

      component =
        Repo.insert!(%SceneComponent{scene_id: scene.id, light_state_id: light_state.id})

      Repo.insert!(%SceneComponentLight{scene_component_id: component.id, light_id: light.id})

      caseta = bridge!(:caseta, "10.77.6.2")

      Repo.insert!(%PicoDevice{
        bridge_id: caseta.id,
        area_id: area.id,
        source_id: "pico-1",
        name: "Den Pico",
        hardware_profile: "5_button",
        metadata: %{
          "control_groups" => [
            %{"id" => "cg-1", "name" => "Lamps", "group_ids" => [], "light_ids" => [light.id]}
          ]
        }
      })

      # The light is gone upstream and the operator chooses Delete.
      ctx = review(hue, normalized([], []))
      plan = ReviewPlan.put_entity_resolution(ctx.plan, "lights", "1", "delete")

      assert [entry] = DestructiveReview.summarize(ctx.bridge, plan)

      # Control: the scene dependency is disclosed.
      assert Enum.any?(entry.dependents, &(&1 =~ "Evening"))

      assert Enum.any?(entry.dependents, &(&1 =~ "Den Pico"))
    end
  end

  # -- fixtures ---------------------------------------------------------------

  defp bridge!(type, host) do
    credentials =
      case type do
        :hue -> %{"api_key" => "test-key"}
        :ha -> %{"token" => "test-token"}
        :caseta -> %{"cert_path" => "cert", "key_path" => "key", "cacert_path" => "ca"}
      end

    insert_bridge!(%{
      type: type,
      name: "#{type} bridge",
      host: host,
      credentials: credentials,
      enabled: true
    })
  end

  defp hue_light(id, uniqueid, mac \\ nil) do
    %{
      source: :hue,
      source_id: id,
      name: "Hue light #{id}",
      area_source_id: nil,
      capabilities: %{brightness: true, color: false, color_temp: false},
      identifiers: %{"mac" => mac},
      metadata: %{"uniqueid" => uniqueid}
    }
  end

  defp hue_group(id, members) do
    %{
      source: :hue,
      source_id: id,
      name: "Hue group #{id}",
      classification: "group",
      area_source_id: nil,
      type: "group",
      capabilities: %{},
      metadata: %{"type" => "LightGroup", "members" => members}
    }
  end

  defp ha_light(entity_id, unique_id, mac \\ nil) do
    %{
      source: :ha,
      source_id: entity_id,
      name: entity_id,
      area_source_id: nil,
      capabilities: %{brightness: true, color: false, color_temp: false},
      identifiers: %{"mac" => mac, "serial" => nil, "ieee" => nil},
      metadata: %{"entity_id" => entity_id, "unique_id" => unique_id, "members" => []}
    }
  end

  defp ha_group(entity_id, members) do
    %{
      source: :ha,
      source_id: entity_id,
      name: entity_id,
      classification: "ha_group",
      area_source_id: nil,
      type: "group",
      capabilities: %{},
      metadata: %{
        "entity_id" => entity_id,
        "unique_id" => "uid-" <> entity_id,
        "platform" => "group",
        "members" => members
      }
    }
  end

  # The shape the normalizers emit: every bridge-reported member appears in
  # `memberships.group_lights`, whether or not it is a light in this inventory.
  defp normalized(lights, groups) do
    %{
      areas: [],
      lights: lights,
      groups: groups,
      memberships: %{
        group_lights:
          Enum.flat_map(groups, fn group ->
            Enum.map(
              group.metadata["members"],
              &%{group_source_id: group.source_id, light_source_id: &1}
            )
          end)
      }
    }
  end

  defp native_light_with_hidden_duplicate(hue_host, ha_host) do
    hue = bridge!(:hue, hue_host)

    assert {:ok, _} =
             initial_import(
               hue,
               normalized([hue_light("1", "hue-uid-1", "aa:bb:cc:00:00:02")], [])
             )

    ha = bridge!(:ha, ha_host)

    assert {:ok, _} =
             initial_import(
               ha,
               normalized([ha_light("light.wrapper", "wrapper-uid", "aa:bb:cc:00:00:02")], [])
             )

    native = Repo.get_by!(Light, bridge_id: hue.id, source_id: "1")
    hidden = Repo.get_by!(Light, bridge_id: ha.id, source_id: "light.wrapper")

    # Controls: the Home Assistant wrapper was imported as a hidden duplicate.
    assert hidden.canonical_light_id == native.id
    refute hidden.enabled
    assert is_nil(hidden.area_id)

    {hue, native, hidden}
  end

  # -- the reimport LiveView's sequence -----------------------------------------

  defp bridge_import!(bridge, normalized) do
    Repo.insert!(%BridgeImport{
      bridge_id: bridge.id,
      raw_blob: %{},
      normalized_blob: normalized,
      status: :normalized,
      imported_at: DateTime.utc_now() |> DateTime.truncate(:second)
    })
  end

  defp initial_import(bridge, normalized, plan_fun \\ & &1) do
    plan = normalized |> Plan.build_default() |> plan_fun.()

    Import.apply_review(
      Repo.get!(Bridge, bridge.id),
      bridge_import!(bridge, normalized),
      normalized,
      plan
    )
  end

  defp review(bridge, normalized) do
    bridge = Repo.get!(Bridge, bridge.id)
    areas = Repo.all(from(a in Area, order_by: [asc: a.name]))
    reimport = ReimportPlan.build(normalized, NormalizeFromDb.normalize(bridge), areas)

    review =
      ReimportReview.build(
        bridge,
        normalized,
        reimport,
        reimport.plan,
        Repo.all(from(l in Light, where: l.bridge_id == ^bridge.id, preload: [:area])),
        Repo.all(from(g in Group, where: g.bridge_id == ^bridge.id, preload: [:area, :lights])),
        areas
      )

    %{
      bridge: bridge,
      normalized: normalized,
      reimport: reimport,
      plan: reimport.plan,
      review: review
    }
  end

  defp apply_review(ctx, plan \\ nil) do
    Import.apply_review(
      ctx.bridge,
      bridge_import!(ctx.bridge, ctx.normalized),
      ctx.normalized,
      plan || ctx.plan
    )
  end

  defp item(ctx, type, source_id) do
    (ctx.review.removed ++ ctx.review.existing ++ ctx.review.new)
    |> Enum.flat_map(& &1.items)
    |> Enum.find(&(&1.type == type and &1.source_id == source_id))
  end

  defp member_source_ids(bridge, group_source_id) do
    Repo.all(
      from(gl in GroupLight,
        join: g in Group,
        on: g.id == gl.group_id,
        join: l in Light,
        on: l.id == gl.light_id,
        where: g.bridge_id == ^bridge.id and g.source_id == ^group_source_id,
        order_by: [asc: l.source_id],
        select: l.source_id
      )
    )
  end
end
