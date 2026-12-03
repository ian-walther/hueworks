defmodule Hueworks.Schemas.Name do
  @moduledoc """
  The rules a saved name of a light state, scene, or Area follows: it is trimmed, it is at
  most 120 characters, and it is not already used in its scope (light states and Areas
  across the install, scenes within their Area).

  For a schema with a `display_name` (scenes and Areas), the rules apply to the name people
  see: `display_name` when set, else `name` (`Hueworks.Util.display_name/1`). A blank
  `display_name` is stored as nil, and a new or renamed row is compared with the other
  rows' shown names, not their hidden `name`. Light states have only `name`.

  Uniqueness is checked only when the shown name (or its scope) changes and has no index
  behind it, so rows that already share a name keep saving. Comparison is exact after
  trimming.
  """

  import Ecto.Changeset
  import Ecto.Query, only: [from: 2, where: 3]

  alias Hueworks.Repo

  @max_length 120

  def max_length, do: @max_length

  @doc """
  The first of "<base> Copy", "<base> Copy 2", "<base> Copy 3", ... for which `taken?`
  answers false. The base is shortened by characters, then trimmed, so the whole name is
  at most #{@max_length} characters.
  """
  def free_copy_name(base, taken?) when is_binary(base) and is_function(taken?, 1) do
    Stream.iterate(1, &(&1 + 1))
    |> Stream.map(&copy_name(base, &1))
    |> Enum.find(&(not taken?.(&1)))
  end

  defp copy_name(base, n) do
    suffix = if n == 1, do: " Copy", else: " Copy #{n}"

    base
    |> String.trim()
    |> String.slice(0, @max_length - String.length(suffix))
    |> String.trim()
    |> Kernel.<>(suffix)
  end

  def validate(%Ecto.Changeset{} = changeset, scope_fields \\ []) when is_list(scope_fields) do
    changeset =
      changeset
      |> update_change(:name, &trim/1)
      |> validate_length(:name, max: @max_length)

    if shown_name?(changeset) do
      changeset
      |> update_change(:display_name, &blank_to_nil/1)
      |> validate_length(:display_name, max: @max_length)
      |> validate_shown_unique(scope_fields)
    else
      unsafe_validate_unique(changeset, [:name | scope_fields], Repo)
    end
  end

  defp shown_name?(%Ecto.Changeset{data: %schema{}}),
    do: :display_name in schema.__schema__(:fields)

  defp validate_shown_unique(changeset, scope_fields) do
    shown = shown_name(changeset)

    cond do
      not is_binary(shown) or Keyword.has_key?(changeset.errors, :name) or
          Keyword.has_key?(changeset.errors, :display_name) ->
        changeset

      shown == shown_name_before(changeset) and
          not Enum.any?(scope_fields, &Map.has_key?(changeset.changes, &1)) ->
        changeset

      taken?(changeset, shown, scope_fields) ->
        add_error(changeset, error_field(changeset), "has already been taken",
          validation: :unsafe_unique,
          fields: [:name | scope_fields]
        )

      true ->
        changeset
    end
  end

  defp shown_name(changeset),
    do: get_field(changeset, :display_name) || get_field(changeset, :name)

  defp shown_name_before(%Ecto.Changeset{data: %{id: nil}}), do: nil
  defp shown_name_before(%Ecto.Changeset{data: data}), do: data.display_name || data.name

  defp taken?(%Ecto.Changeset{data: %schema{} = data} = changeset, shown, scope_fields) do
    query =
      from(row in schema,
        where: fragment("coalesce(?, ?)", row.display_name, row.name) == ^shown
      )

    query =
      Enum.reduce(scope_fields, query, fn field, query ->
        case get_field(changeset, field) do
          nil -> where(query, [row], is_nil(field(row, ^field)))
          value -> where(query, [row], field(row, ^field) == ^value)
        end
      end)

    query =
      case data.id do
        nil -> query
        id -> where(query, [row], row.id != ^id)
      end

    Repo.exists?(query)
  end

  # The error goes on the field that carries the shown name.
  defp error_field(changeset) do
    if get_field(changeset, :display_name), do: :display_name, else: :name
  end

  defp trim(name) when is_binary(name), do: String.trim(name)
  defp trim(name), do: name

  defp blank_to_nil(name) when is_binary(name) do
    case String.trim(name) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(name), do: name
end
