defmodule Hueworks.Control.Light do
  @moduledoc """
  Dispatcher for light control commands.
  """

  alias Hueworks.Control.{
    CasetaPayload,
    DispatchReceipt,
    HomeAssistantPayload,
    HuePayload,
    Z2MPayload
  }

  alias Hueworks.Control.{
    CasetaClient,
    HomeAssistantBridge,
    HomeAssistantClient,
    HueBridge,
    HueClient,
    Z2MBridge,
    Z2MClient
  }

  def dispatch_state(light, desired, opts \\ %{}) when is_map(desired) do
    dispatch(light, {:set_state, desired}, normalize_apply_opts(opts))
  end

  defp dispatch(%{source: :hue} = light, action, apply_opts) do
    with {:ok, host, api_key} <- HueBridge.credentials_for(light),
         payload when is_map(payload) <- HuePayload.action_payload(action, apply_opts),
         {:ok, _resp} <-
           HueClient.request(host, api_key, "/lights/#{light.source_id}/state", payload) do
      {:ok, DispatchReceipt.new(HuePayload.effective_transition_ms(apply_opts))}
    else
      {:error, _} = error -> error
      :ignore -> :ok
    end
  end

  defp dispatch(%{source: :caseta} = light, action, apply_opts) do
    with {payload, effective_transition_ms} <-
           CasetaPayload.action_payload(action, light, apply_opts),
         {:ok, timings} <- CasetaClient.request(light.bridge_id, payload) do
      {:ok, DispatchReceipt.new(effective_transition_ms, timings)}
    else
      # A refused command will not improve with retries. Timeouts and
      # throttling, including LEAP 408 and 429, still go through backoff.
      {:error, {:http_error, <<code::binary-size(3), _::binary>>, _body}}
      when code in ~w(400 401 403 404 405 410 422) ->
        {:error, {:caseta_rejected, code}}

      {:error, _} = error ->
        error

      :ignore ->
        :ok
    end
  end

  defp dispatch(%{source: :ha} = light, action, apply_opts) do
    with {service, payload} <- HomeAssistantPayload.action_payload(action, light, apply_opts),
         {:ok, _resp} <-
           HomeAssistantBridge.request(light, fn host, token ->
             HomeAssistantClient.request(host, token, service, payload)
           end) do
      {:ok, DispatchReceipt.new(HomeAssistantPayload.effective_transition_ms(apply_opts))}
    else
      {:error, _} = error -> error
      :ignore -> :ok
    end
  end

  defp dispatch(%{source: :z2m} = light, action, apply_opts) do
    with {:ok, config} <- Z2MBridge.connection_for(light),
         payload when is_map(payload) <- Z2MPayload.action_payload(action, light, apply_opts),
         :ok <- Z2MClient.request(config, light, payload) do
      {:ok, DispatchReceipt.new(Z2MPayload.effective_transition_ms(apply_opts))}
    else
      {:error, _} = error -> error
      :ignore -> :ok
    end
  end

  defp dispatch(_light, _action, _apply_opts), do: {:error, :unsupported}

  defp normalize_apply_opts(opts) when is_map(opts), do: opts
  defp normalize_apply_opts(opts) when is_list(opts), do: Map.new(opts)
  defp normalize_apply_opts(_opts), do: %{}
end
