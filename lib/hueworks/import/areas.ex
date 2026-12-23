defmodule Hueworks.Import.Areas do
  @moduledoc false

  import Ecto.Query, only: [from: 2]

  alias Hueworks.Areas
  alias Hueworks.Import.Normalize
  alias Hueworks.Repo
  alias Hueworks.Schemas.{Area, Name}
  alias Hueworks.Util

  def upsert_all(areas, plan) do
    for area <- areas,
        id = Normalize.entity_source_id(area),
        area_id = upsert(area, Normalize.fetch(plan, id) || %{}),
        into: %{},
        do: {id, area_id}
  end

  def upsert(area, plan) do
    case Normalize.fetch(plan, :action) || "create" do
      "skip" ->
        nil

      "merge" ->
        plan
        |> Normalize.fetch(:target_area_id)
        |> Util.parse_optional_integer()
        |> then(fn
          nil -> nil
          id -> if Repo.get(Area, id), do: id
        end)

      _ ->
        name = Normalize.fetch(area, :name) || "Area"
        normalized_name = Normalize.normalize_area_name(name)
        stored_name = stored_area_name(name)

        case existing_area(normalized_name, stored_name) do
          nil ->
            %Area{}
            |> Area.changeset(%{
              name: stored_name,
              metadata: %{"normalized_name" => normalized_name}
            })
            |> Repo.insert!()
            |> Map.fetch!(:id)

          area ->
            area.id
        end
    end
  end

  # The name the Area changeset would store, cut to the length it accepts, so a long room
  # name from a bridge imports instead of failing the Area name check.
  defp stored_area_name(name) when is_binary(name),
    do: name |> String.trim() |> String.slice(0, Name.max_length()) |> String.trim()

  defp stored_area_name(name), do: name

  # Area names may already repeat; the lowest-ID match is the one ReviewPlan offers too. An
  # Area with exactly the name the new one would be stored under is reused as well (SQLite's
  # `lower/1` folds only ASCII), and so is an Area that shows that name (its `display_name`),
  # since Area names are unique by the name people see; so the create never trips the Area
  # name check.
  defp existing_area(normalized_name, stored_name) do
    from(r in Area,
      where: fragment("lower(?)", r.name) == ^normalized_name,
      order_by: [asc: r.id],
      limit: 1
    )
    |> Repo.one()
    |> Kernel.||(Areas.get_area_by_name(stored_name))
  end
end
