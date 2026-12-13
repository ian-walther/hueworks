defmodule Hueworks.Control.Planner.Action do
  @moduledoc false

  def new({type, id}, bridge_id, desired, members, apply_opts, context) do
    ids = Enum.to_list(members)

    revisions =
      for id <- ids,
          {:ok, revision} <- [Map.fetch(context.desired_revisions_by_light, id)],
          into: %{},
          do: {{:light, id}, revision}

    %{
      type: type,
      id: id,
      bridge_id: bridge_id,
      desired: desired,
      light_ids: ids,
      area_id: context.area_id
    }
    |> put_nonempty(:operation, context.operation)
    |> put_nonempty(:apply_opts, apply_opts)
    |> put_nonempty(:desired_revisions, revisions)
    |> put_nonempty(
      :force_dispatch_light_ids,
      Enum.filter(ids, &MapSet.member?(context.force_dispatch_light_ids, &1))
    )
  end

  defp put_nonempty(action, key, value) when value not in [nil, %{}, []],
    do: Map.put(action, key, value)

  defp put_nonempty(action, _, _), do: action
end
