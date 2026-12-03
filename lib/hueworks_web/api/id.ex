defmodule HueworksWeb.Api.Id do
  @moduledoc """
  Parses a record ID taken from an API path.
  """

  # SQLite stores integers as signed 64-bit; a larger value cannot name a row and makes
  # the driver raise.
  @max_id 9_223_372_036_854_775_807

  @doc """
  Returns `{:ok, id}` for a positive integer that fits a database ID, `{:error, :invalid_id}`
  otherwise.
  """
  def parse(id) when is_binary(id) do
    case Integer.parse(id) do
      {value, ""} when value > 0 and value <= @max_id -> {:ok, value}
      _ -> {:error, :invalid_id}
    end
  end

  def parse(_id), do: {:error, :invalid_id}
end
