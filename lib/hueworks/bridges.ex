defmodule Hueworks.Bridges do
  @moduledoc """
  Bridge lifecycle helpers.
  """

  import Ecto.Query, only: [from: 2, limit: 2]

  alias Hueworks.Credentials
  alias Hueworks.DomainEvents
  alias Hueworks.HomeAssistant.Export, as: HomeAssistantExport
  alias Hueworks.HomeKit
  alias Hueworks.Import.GroupCompleteness
  alias Hueworks.Repo

  alias Hueworks.Schemas.{
    Bridge,
    BridgeImport,
    Group,
    GroupLight,
    Light,
    PicoDevice,
    SceneComponentLight
  }

  def list_bridges do
    Repo.all(Bridge)
  end

  def any_bridges?, do: Repo.exists?(Bridge)

  def ha_import_order_risk do
    lights =
      Repo.aggregate(
        from(l in Light,
          where: l.source == :ha and is_nil(l.canonical_light_id)
        ),
        :count,
        :id
      )

    groups =
      Repo.aggregate(
        from(g in Group,
          where: g.source == :ha and is_nil(g.canonical_group_id)
        ),
        :count,
        :id
      )

    %{lights: lights, groups: groups, total: lights + groups}
  end

  def get_bridge(id), do: Repo.get(Bridge, id)

  def imported?(%Bridge{} = bridge) do
    bridge.import_complete or bridge_has_entities?(bridge.id)
  end

  def import_summary(%Bridge{id: bridge_id}, plan) when is_map(plan) do
    lights =
      Repo.all(
        from(l in Light,
          where: l.bridge_id == ^bridge_id,
          select: {l.canonical_light_id, l.area_id}
        )
      )

    groups =
      Repo.all(
        from(g in Group,
          where: g.bridge_id == ^bridge_id,
          select: {g.canonical_group_id, g.area_id}
        )
      )

    visible_lights =
      Enum.reject(lights, fn {canonical_id, _area_id} -> is_integer(canonical_id) end)

    visible_groups =
      Enum.reject(groups, fn {canonical_id, _area_id} -> is_integer(canonical_id) end)

    area_actions = plan |> fetch_map(:areas) |> action_counts()

    area_ids =
      (visible_lights ++ visible_groups)
      |> Enum.map(fn {_canonical_id, area_id} -> area_id end)
      |> Enum.filter(&is_integer/1)
      |> Enum.uniq()
      |> Enum.sort()

    %{
      lights: length(visible_lights),
      groups: length(visible_groups),
      hidden_duplicates:
        length(lights) + length(groups) - length(visible_lights) - length(visible_groups),
      unassigned:
        Enum.count(visible_lights ++ visible_groups, fn {_canonical_id, area_id} ->
          is_nil(area_id)
        end),
      areas_created: Map.get(area_actions, "create", 0),
      areas_merged: Map.get(area_actions, "merge", 0),
      areas_skipped: Map.get(area_actions, "skip", 0),
      entities_skipped:
        count_unselected(fetch_map(plan, :lights)) + count_unselected(fetch_map(plan, :groups)),
      first_area_id: List.first(area_ids)
    }
  end

  def latest_import(%Bridge{id: bridge_id}), do: latest_import(bridge_id)

  def latest_import(bridge_id) when is_integer(bridge_id) do
    BridgeImport
    |> for_bridge(bridge_id)
    |> order_by_latest()
    |> limit(1)
    |> Repo.one()
  end

  def list_imports_for_bridge(bridge_or_id, opts \\ [])

  def list_imports_for_bridge(%Bridge{id: bridge_id}, opts),
    do: list_imports_for_bridge(bridge_id, opts)

  def list_imports_for_bridge(bridge_id, opts) when is_integer(bridge_id) and is_list(opts) do
    bridge_id
    |> imports_query(opts)
    |> Repo.all()
  end

  def prune_imports_for_bridge(%Bridge{id: bridge_id}), do: prune_imports_for_bridge(bridge_id)

  def prune_imports_for_bridge(bridge_id, keep_count \\ 5)
      when is_integer(bridge_id) and is_integer(keep_count) and keep_count > 0 do
    keep_ids =
      bridge_id
      |> imports_query(limit: keep_count)
      |> select_import_id()
      |> Repo.all()

    Repo.delete_all(
      from(bi in BridgeImport,
        where: bi.bridge_id == ^bridge_id and bi.id not in ^keep_ids
      )
    )
  end

  def delete_entities(%Bridge{} = bridge) do
    light_ids =
      Repo.all(from(l in Light, where: l.bridge_id == ^bridge.id, select: l.id))

    group_ids =
      Repo.all(from(g in Group, where: g.bridge_id == ^bridge.id, select: g.id))

    result =
      Repo.transaction(fn ->
        losing_members = groups_losing_members(light_ids)
        hidden = delete_hidden_duplicates!(light_ids, group_ids)

        if light_ids != [] do
          Repo.delete_all(from(scl in SceneComponentLight, where: scl.light_id in ^light_ids))
          Repo.delete_all(from(gl in GroupLight, where: gl.light_id in ^light_ids))
        end

        if group_ids != [] do
          Repo.delete_all(from(gl in GroupLight, where: gl.group_id in ^group_ids))
        end

        Repo.delete_all(from(g in Group, where: g.bridge_id == ^bridge.id))
        Repo.delete_all(from(l in Light, where: l.bridge_id == ^bridge.id))
        Repo.delete_all(from(pd in PicoDevice, where: pd.bridge_id == ^bridge.id))

        Repo.update_all(
          from(b in Bridge, where: b.id == ^bridge.id),
          set: [import_complete: false]
        )

        record_surviving_groups!(losing_members, group_ids, hidden)
        hidden
      end)

    case result do
      {:ok, {hidden_light_ids, hidden_group_ids}} ->
        remove_deleted_entities(light_ids ++ hidden_light_ids, group_ids ++ hidden_group_ids)
        {:ok, :ok}

      _ ->
        result
    end
  end

  def delete_unchecked_entities(%Bridge{} = bridge, light_external_ids, group_external_ids) do
    light_ids =
      light_external_ids
      |> normalize_ids()
      |> fetch_light_ids(bridge.id)

    group_ids =
      group_external_ids
      |> normalize_ids()
      |> fetch_group_ids(bridge.id)

    result =
      Repo.transaction(fn ->
        losing_members = groups_losing_members(light_ids)
        hidden = delete_hidden_duplicates!(light_ids, group_ids)

        if light_ids != [] do
          Repo.delete_all(from(scl in SceneComponentLight, where: scl.light_id in ^light_ids))
          Repo.delete_all(from(gl in GroupLight, where: gl.light_id in ^light_ids))
        end

        if group_ids != [] do
          Repo.delete_all(from(gl in GroupLight, where: gl.group_id in ^group_ids))
        end

        if group_ids != [] do
          Repo.delete_all(from(g in Group, where: g.id in ^group_ids))
        end

        if light_ids != [] do
          Repo.delete_all(from(l in Light, where: l.id in ^light_ids))
        end

        if bridge.type == :caseta do
          Repo.delete_all(from(pd in PicoDevice, where: pd.bridge_id == ^bridge.id))
        end

        record_surviving_groups!(losing_members, group_ids, hidden)
        hidden
      end)

    case result do
      {:ok, {hidden_light_ids, hidden_group_ids}} ->
        remove_deleted_entities(light_ids ++ hidden_light_ids, group_ids ++ hidden_group_ids)
        {:ok, :ok}

      _ ->
        result
    end
  end

  def delete_bridge(%Bridge{} = bridge) do
    light_ids =
      Repo.all(from(l in Light, where: l.bridge_id == ^bridge.id, select: l.id))

    group_ids =
      Repo.all(from(g in Group, where: g.bridge_id == ^bridge.id, select: g.id))

    result =
      Repo.transaction(fn ->
        losing_members = groups_losing_members(light_ids)
        hidden = delete_hidden_duplicates!(light_ids, group_ids)

        case Repo.delete(bridge) do
          {:ok, deleted_bridge} ->
            record_surviving_groups!(losing_members, group_ids, hidden)
            {deleted_bridge, hidden}

          {:error, changeset} ->
            Repo.rollback(changeset)
        end
      end)

    case result do
      {:ok, {deleted_bridge, {hidden_light_ids, hidden_group_ids}}} ->
        remove_deleted_entities(light_ids ++ hidden_light_ids, group_ids ++ hidden_group_ids)
        close_bridge_runtime(bridge)
        delete_stored_credential_files(bridge)
        {:ok, deleted_bridge}

      {:error, _changeset} = error ->
        error
    end
  end

  # After a committed delete: unpublish the entities from the Home Assistant export, and
  # rebuild HomeKit once so it stops publishing them. A rebuild drops every HomeKit session,
  # so nothing is reloaded when nothing was deleted.
  defp remove_deleted_entities(light_ids, group_ids) do
    Enum.each(light_ids, &HomeAssistantExport.remove_light/1)
    Enum.each(group_ids, &HomeAssistantExport.remove_group/1)

    if light_ids != [] or group_ids != [] do
      HomeKit.reload()
    end

    :ok
  end

  # Hidden duplicates (disabled, no Area) whose canonical link targets a light or group being
  # deleted go with it, membership rows included. A visible linked row is left for the
  # foreign key to unlink. Returns the deleted `{light_ids, group_ids}`.
  defp delete_hidden_duplicates!(light_ids, group_ids) do
    hidden_light_ids = hidden_duplicate_light_ids(light_ids)

    hidden_group_ids =
      if group_ids == [] do
        []
      else
        Repo.all(
          from(g in Group,
            where:
              g.canonical_group_id in ^group_ids and g.enabled == false and is_nil(g.area_id),
            select: g.id
          )
        )
      end

    if hidden_light_ids != [] do
      Repo.delete_all(from(scl in SceneComponentLight, where: scl.light_id in ^hidden_light_ids))
      Repo.delete_all(from(gl in GroupLight, where: gl.light_id in ^hidden_light_ids))
      Repo.delete_all(from(l in Light, where: l.id in ^hidden_light_ids))
    end

    if hidden_group_ids != [] do
      Repo.delete_all(from(gl in GroupLight, where: gl.group_id in ^hidden_group_ids))
      Repo.delete_all(from(g in Group, where: g.id in ^hidden_group_ids))
    end

    {hidden_light_ids, hidden_group_ids}
  end

  defp hidden_duplicate_light_ids([]), do: []

  defp hidden_duplicate_light_ids(light_ids) do
    Repo.all(
      from(l in Light,
        where: l.canonical_light_id in ^light_ids and l.enabled == false and is_nil(l.area_id),
        select: l.id
      )
    )
  end

  # The groups holding a light about to be deleted, its hidden duplicates included: a Home
  # Assistant group that holds a hidden duplicate of this bridge's lamp loses that member.
  # Read before the rows go.
  defp groups_losing_members(light_ids) do
    case light_ids ++ hidden_duplicate_light_ids(light_ids) do
      [] ->
        []

      ids ->
        Repo.all(
          from(gl in GroupLight, where: gl.light_id in ^ids, distinct: true, select: gl.group_id)
        )
    end
  end

  # A surviving group that lost a tracked member is recorded again, so it is not used for
  # dispatch until a reimport resolves it. The deleted groups are not recorded.
  defp record_surviving_groups!(
         group_ids,
         deleted_group_ids,
         {_hidden_light_ids, hidden_group_ids}
       ) do
    (group_ids -- (deleted_group_ids ++ hidden_group_ids))
    |> GroupCompleteness.record()
  end

  # A deleted bridge keeps no session: its cached credentials go, its on-demand control
  # client closes, and the event-stream managers stop its connection.
  defp close_bridge_runtime(%Bridge{id: bridge_id, type: type}) do
    Hueworks.Control.BridgeCredentialsCache.invalidate(type, bridge_id)
    if type == :z2m, do: Hueworks.Control.Z2MClient.stop(bridge_id)
    DomainEvents.bridge_deleted(bridge_id)
  end

  # Only files inside HueWorks' own credentials folder are removed; a seeded bridge can
  # name certificate files kept somewhere else. A file another bridge row still names (two
  # seed entries sharing one key or CA file) is that bridge's credential and stays. Runs
  # after the row is deleted; paths are compared expanded, so `..` in a path matches.
  defp delete_stored_credential_files(%Bridge{} = bridge) do
    root = String.trim_trailing(Credentials.root_path(), "/") <> "/"
    in_use = credential_paths_in_use()

    bridge
    |> credential_paths()
    |> Enum.filter(&(&1 |> Path.expand() |> String.starts_with?(root)))
    |> Enum.reject(&MapSet.member?(in_use, Path.expand(&1)))
    |> Credentials.delete_paths()
  end

  defp credential_paths(%Bridge{} = bridge) do
    credentials = Bridge.credentials_struct(bridge)

    [:cert_path, :key_path, :cacert_path]
    |> Enum.map(&Map.get(credentials, &1))
    |> Enum.filter(&is_binary/1)
  end

  defp credential_paths_in_use do
    Bridge
    |> Repo.all()
    |> Enum.flat_map(&credential_paths/1)
    |> MapSet.new(&Path.expand/1)
  end

  defp imports_query(bridge_id, opts) do
    status = Keyword.get(opts, :status)
    limit_value = Keyword.get(opts, :limit)

    BridgeImport
    |> for_bridge(bridge_id)
    |> maybe_filter_status(status)
    |> order_by_latest()
    |> maybe_limit(limit_value)
  end

  defp for_bridge(query, bridge_id) do
    from(bi in query, where: bi.bridge_id == ^bridge_id)
  end

  defp maybe_filter_status(query, nil), do: query

  defp maybe_filter_status(query, status) do
    from(bi in query, where: bi.status == ^status)
  end

  defp order_by_latest(query) do
    from(bi in query, order_by: [desc: bi.id])
  end

  defp maybe_limit(query, nil), do: query

  defp maybe_limit(query, limit_value) when is_integer(limit_value),
    do: from(bi in query, limit: ^limit_value)

  defp select_import_id(query) do
    from(bi in query, select: bi.id)
  end

  defp fetch_map(map, key) do
    case Map.get(map, key) || Map.get(map, Atom.to_string(key)) do
      value when is_map(value) -> value
      _ -> %{}
    end
  end

  defp action_counts(area_plan) do
    area_plan
    |> Map.values()
    |> Enum.reduce(%{}, fn entry, counts ->
      action = if is_map(entry), do: Map.get(entry, "action") || Map.get(entry, :action)

      if action in ["create", "merge", "skip"] do
        Map.update(counts, action, 1, &(&1 + 1))
      else
        counts
      end
    end)
  end

  defp count_unselected(entity_plan) do
    Enum.count(entity_plan, fn
      {_source_id, false} ->
        true

      {_source_id, entry} when is_map(entry) ->
        Map.get(entry, "selected", Map.get(entry, :selected, true)) == false

      _ ->
        false
    end)
  end

  defp normalize_ids(ids) do
    ids
    |> List.wrap()
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
  end

  defp fetch_light_ids([], _bridge_id), do: []

  defp fetch_light_ids(external_ids, bridge_id) do
    Repo.all(
      from(l in Light,
        where: l.bridge_id == ^bridge_id and l.external_id in ^external_ids,
        select: l.id
      )
    )
  end

  defp fetch_group_ids([], _bridge_id), do: []

  defp fetch_group_ids(external_ids, bridge_id) do
    Repo.all(
      from(g in Group,
        where: g.bridge_id == ^bridge_id and g.external_id in ^external_ids,
        select: g.id
      )
    )
  end

  defp bridge_has_entities?(bridge_id) do
    Repo.exists?(from(l in Light, where: l.bridge_id == ^bridge_id)) or
      Repo.exists?(from(g in Group, where: g.bridge_id == ^bridge_id))
  end
end
