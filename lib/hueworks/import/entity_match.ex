defmodule Hueworks.Import.EntityMatch do
  @moduledoc """
  The one rule reimport plan, review, and apply use to find the existing row an incoming
  bridge entity is.

  `existing` is a list of rows (or plan-side records) carrying `id`, `source_id`,
  `external_id`, and `metadata`. All three callers build it from the rows' own columns, so
  they agree about rows imported before the stored import record had its current shape. The
  result is that row, `:ambiguous`, or `nil` (no row; the entity is new).

  - A row's stable key is its stored `external_id`. A Home Assistant row written before the
    registry `unique_id` became the stable key holds its entity ID there (its fallback
    identity, equal to its source ID) and the `unique_id` in its metadata; that `unique_id`
    is its key whenever no row holds the incoming key in `external_id`.
  - A row with the incoming source ID is a confident match only when its stored
    `external_id` is nil, equals the incoming stable key, or is its own source ID with no
    other key in its metadata. Otherwise the source ID was reused by something else and the
    match is ambiguous; a reimport review then asks, and nothing is rewritten until the
    operator chooses "same entity", which `same_entity_allowed/3` decides.
  - A source-ID row and a different row holding the incoming stable key is ambiguous.
  - Without a source-ID row, a single row holding the incoming stable key matches; several
    are ambiguous.
  """

  alias Hueworks.Import.{Identifiers, Normalize}

  def match_existing(existing, incoming, type) when type in [:light, :group] do
    by_source_id = source_id_match(existing, incoming)
    external_id = external_id(incoming, type)
    external_matches = key_holders(existing, external_id)

    cond do
      by_source_id && Enum.any?(external_matches, &(&1.id != by_source_id.id)) ->
        :ambiguous

      by_source_id && confident_source_match?(by_source_id, external_id) ->
        by_source_id

      by_source_id ->
        :ambiguous

      true ->
        unique_external_match(external_matches)
    end
  end

  @doc "The row holding the incoming entity's source ID, which \"same entity\" refreshes."
  def source_id_match(existing, incoming) do
    source_id = Normalize.entity_source_id(incoming)
    Enum.find(existing, &(&1.source_id == source_id))
  end

  @doc """
  The source IDs of the incoming entities for which "same entity" may refresh the row
  holding their source ID: the match is ambiguous only because that row's stored key
  conflicts with the incoming one, no other row holds the incoming key, and no other
  incoming entity matches that row. Any other shape would leave two rows sharing one key, or
  one row written twice with two devices' facts. Computed once over the whole incoming list.
  """
  def same_entity_allowed(existing, incoming_list, type) when type in [:light, :group] do
    matches =
      Enum.map(incoming_list, fn incoming ->
        {Normalize.entity_source_id(incoming), incoming, match_existing(existing, incoming, type)}
      end)

    claimed_by =
      Enum.reduce(matches, %{}, fn
        {source_id, _incoming, %{id: id}}, acc -> Map.put(acc, id, source_id)
        _other, acc -> acc
      end)

    matches
    |> Enum.filter(fn
      {source_id, incoming, :ambiguous} when is_binary(source_id) ->
        case source_id_match(existing, incoming) do
          nil ->
            false

          row ->
            Enum.all?(key_holders(existing, external_id(incoming, type)), &(&1.id == row.id)) and
              Map.get(claimed_by, row.id, source_id) == source_id
        end

      _other ->
        false
    end)
    |> MapSet.new(fn {source_id, _incoming, _match} -> source_id end)
  end

  # The rows holding a key: in the `external_id` column, or, when no row holds it there, as
  # the metadata `unique_id` of a row that still holds its fallback key.
  defp key_holders(existing, key) when is_binary(key) do
    case Enum.filter(existing, &(&1.external_id == key)) do
      [] -> Enum.filter(existing, &(legacy_key(&1) == key))
      holders -> holders
    end
  end

  defp key_holders(_existing, _key), do: []

  defp confident_source_match?(%{external_id: stored} = row, incoming_external_id) do
    cond do
      is_nil(stored) -> true
      stored == incoming_external_id -> true
      stored == row.source_id -> legacy_key(row) in [nil, incoming_external_id]
      true -> false
    end
  end

  # The registry `unique_id` a row whose `external_id` is still its fallback (its own source
  # ID) carries in its metadata, if any. A number is compared as the string an incoming
  # entity's key is turned into (`Normalize.normalize_source_id/1`).
  defp legacy_key(%{external_id: stored, source_id: source_id} = row)
       when is_binary(stored) and stored == source_id do
    case row
         |> Map.get(:metadata)
         |> Normalize.fetch("unique_id")
         |> Normalize.normalize_source_id() do
      key when is_binary(key) and key != stored -> key
      _other -> nil
    end
  end

  defp legacy_key(_row), do: nil

  defp unique_external_match([record]), do: record
  defp unique_external_match([]), do: nil
  defp unique_external_match(_external_matches), do: :ambiguous

  defp external_id(incoming, :light), do: Identifiers.light_external_id(incoming)
  defp external_id(incoming, :group), do: Identifiers.group_external_id(incoming)
end
