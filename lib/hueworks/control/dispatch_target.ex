defmodule Hueworks.Control.DispatchTarget do
  @moduledoc """
  Revalidate a planned action in its bridge worker. The same snapshot used to
  check membership and effective intent must be used to encode the command.
  """
  import Ecto.Query, only: [from: 2, subquery: 1]

  alias Hueworks.Control.{DesiredState, GroupTemperature, LightStateSemantics, Recalibration}
  alias Hueworks.Import.GroupCompleteness
  alias Hueworks.Repo
  alias Hueworks.Schemas.{ExtendedWarmProfile, Group, GroupLight, Light}

  @fields ~w(id source source_id bridge_id area_id supports_brightness supports_color
    supports_temp reported_min_kelvin reported_max_kelvin actual_min_kelvin
    actual_max_kelvin extended_warm_profile_id)a

  # Keep the planner and worker projections identical, including Hue's fallback
  # mired bounds. Do not join the normalized import or the raw device payload.
  def projection(schema) do
    from(e in schema,
      select: map(e, ^@fields),
      select_merge: %{metadata: type(fragment("json_remove(?, '$.raw')", e.metadata), :map)}
    )
  end

  def prepare(%{area_id: area_id} = action) when is_integer(area_id) do
    with true <- Recalibration.remaining_targets(action, action.light_ids) == action.light_ids,
         {:ok, entity} <- target(action),
         true <- DesiredState.action_current?(action) do
      {:ok, Map.put(action, :dispatch_entity, entity)}
    else
      _ -> :replan
    end
  end

  def prepare(action), do: {:ok, action}

  defp target(%{type: :light, id: id} = action) do
    light =
      Repo.one(
        from(l in subquery(projection(Light)),
          where: l.id == ^id,
          left_join: p in ExtendedWarmProfile,
          on: p.id == l.extended_warm_profile_id,
          select: merge(l, %{extended_warm_profile: p})
        )
      )

    if light && matches_intent?(light, action), do: {:ok, light}, else: :replan
  end

  defp target(%{type: :group, id: id} = action) do
    # One query: a membership edit must not slip between the two checks.
    rows =
      Repo.all(
        from(g in subquery(projection(Group)),
          where: g.id == ^id,
          left_join: p in ExtendedWarmProfile,
          on: p.id == g.extended_warm_profile_id,
          join: gl in GroupLight,
          on: gl.group_id == g.id,
          join: l in subquery(projection(Light)),
          on: l.id == gl.light_id,
          left_join: lp in ExtendedWarmProfile,
          on: lp.id == l.extended_warm_profile_id,
          select: {g, p, l, lp}
        )
      )

    with [{group, profile, _, _} | _] <- rows,
         true <- same_location?(group, action) and GroupCompleteness.complete?(group.metadata),
         members =
           Enum.map(rows, fn {_, _, light, p} -> Map.put(light, :extended_warm_profile, p) end),
         true <- MapSet.new(members, & &1.id) == MapSet.new(action.light_ids),
         true <- Enum.all?(members, &matches_intent?(&1, action)),
         entity = Map.put(group, :extended_warm_profile, profile),
         true <- GroupTemperature.matches_members?(entity, members, action.desired) do
      {:ok, entity}
    else
      _ -> :replan
    end
  end

  defp same_location?(entity, action),
    do: entity.area_id == action.area_id and entity.bridge_id == action.bridge_id

  defp matches_intent?(light, action) do
    desired = DesiredState.get(:light, light.id)

    same_location?(light, action) and
      LightStateSemantics.effective_desired_for_light(desired, light) == action.desired
  end
end
