defmodule Hueworks.Control.DispatchReceipt do
  @moduledoc false

  @type t :: %__MODULE__{
          effective_transition_ms: non_neg_integer(),
          connection_ms: non_neg_integer() | nil,
          request_ms: non_neg_integer() | nil
        }

  defstruct [:connection_ms, :request_ms, effective_transition_ms: 0]

  def new(duration_ms, %{connection_ms: connect, request_ms: request}) do
    %{new(duration_ms) | connection_ms: connect, request_ms: request}
  end

  def new(duration_ms) when is_integer(duration_ms) and duration_ms >= 0 do
    %__MODULE__{effective_transition_ms: duration_ms}
  end

  def new(_duration_ms), do: %__MODULE__{}
end
