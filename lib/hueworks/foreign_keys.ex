defmodule Hueworks.ForeignKeys do
  @moduledoc """
  Turns a foreign-key violation into a changeset error.

  SQLite reports a foreign-key violation with no constraint name, so
  `Ecto.Changeset.foreign_key_constraint/2` never matches and the write raises
  `Ecto.ConstraintError`. A parent ID from a page can name a row deleted in another tab, so
  writes that take one go through `write/3`, which answers `{:error, changeset}` instead.

  The caller lists every foreign key the changeset can carry, as `{field, schema}` pairs.
  Since SQLite does not say which one failed, `write/3` looks each set ID up after the
  failed statement and puts "does not exist" on those whose parent row is gone. When none
  is missing (a race restored the row), the error goes on `:record`, a field no form has, so
  it never blames a choice the user made.
  """

  import Ecto.Query, only: [from: 2]

  alias Ecto.Changeset
  alias Hueworks.Repo

  def write(%Changeset{} = changeset, foreign_keys, fun)
      when is_list(foreign_keys) and is_function(fun, 1) do
    fun.(changeset)
  rescue
    error in Ecto.ConstraintError ->
      if error.type == :foreign_key do
        {:error,
         changeset
         |> put_missing_parents(foreign_keys)
         |> Map.put(:action, action(changeset))}
      else
        reraise error, __STACKTRACE__
      end
  end

  defp put_missing_parents(changeset, foreign_keys) do
    missing =
      Enum.filter(foreign_keys, fn {field, schema} ->
        case Changeset.get_field(changeset, field) do
          nil -> false
          id -> not Repo.exists?(from(row in schema, where: row.id == ^id))
        end
      end)

    case missing do
      [] ->
        Changeset.add_error(changeset, :record, "refers to a row that no longer exists")

      missing ->
        Enum.reduce(missing, changeset, fn {field, _schema}, acc ->
          Changeset.add_error(acc, field, "does not exist")
        end)
    end
  end

  defp action(%Changeset{data: %{__meta__: %{state: :built}}}), do: :insert
  defp action(%Changeset{}), do: :update
end
