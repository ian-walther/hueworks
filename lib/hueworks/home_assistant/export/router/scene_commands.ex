defmodule Hueworks.HomeAssistant.Export.Router.SceneCommands do
  @moduledoc false

  require Logger

  alias Hueworks.ActiveScenes
  alias Hueworks.Control.TransitionPolicy
  alias Hueworks.HomeAssistant.Export.Entities
  alias Hueworks.HomeAssistant.Export.Messages
  alias Hueworks.HomeAssistant.Export.Publisher
  alias Hueworks.MetaScenes
  alias Hueworks.Scenes
  alias Hueworks.Schemas.Scene

  def handle_scene_command(scene_id, payload) when is_integer(scene_id) and is_binary(payload) do
    case scene_activation_opts(payload) do
      {:ok, opts} -> activate_scene(scene_id, opts)
      :error -> log_invalid_command("scene", scene_id, payload)
    end
  end

  def handle_scene_command(_scene_id, _payload), do: :ok

  def activate_scene(scene_id, opts \\ [])

  def activate_scene(scene_id, opts) when is_integer(scene_id) and is_list(opts) do
    trace = %{source: :home_assistant_mqtt_export}

    case Scenes.activate_scene(scene_id, Keyword.put(opts, :trace, trace)) do
      {:ok, _diff, _updated} ->
        :ok

      {:error, reason} ->
        Logger.warning("HA export scene activation failed: #{inspect(reason)}")
    end
  end

  def activate_scene(_scene_id, _opts), do: :ok

  def handle_meta_scene_command(name, publish_fun) do
    case MetaScenes.activate(name, trace: %{source: :home_assistant_mqtt_export_select}) do
      :ok ->
        Publisher.publish_meta_scene_ready(publish_fun)

      {:error, :not_found} ->
        :ok

      {:error, {:failed_areas, ids}} ->
        Logger.warning("HA meta scene activation failed for Areas #{inspect(ids)}")
        Publisher.publish_meta_scene_ready(publish_fun)
    end
  end

  def handle_area_select_command(area_id, payload)
      when is_integer(area_id) and is_binary(payload) do
    case area_select_command(area_id, payload) do
      {:clear, _opts} ->
        ActiveScenes.clear_for_area(area_id)

      {:select, %Scene{} = scene, opts} ->
        trace = %{source: :home_assistant_mqtt_export_select}

        case Scenes.activate_scene(scene.id, Keyword.put(opts, :trace, trace)) do
          {:ok, _diff, _updated} ->
            :ok

          {:error, reason} ->
            Logger.warning("HA export area select activation failed: #{inspect(reason)}")
        end

      :unknown_option ->
        log_invalid_command("area select", area_id, payload, "unknown option")

      :error ->
        log_invalid_command("area select", area_id, payload)
    end
  end

  def handle_area_select_command(_area_id, _option_label), do: :ok

  defp scene_activation_opts("ON"), do: {:ok, []}

  defp scene_activation_opts(payload) do
    payload
    |> Jason.decode()
    |> case do
      {:ok, %{"transition_ms" => duration_ms}} -> transition_opts(duration_ms)
      _ -> :error
    end
  end

  # A payload that is an advertised option selects that scene, even one that looks like
  # JSON; only a payload that matches no option is read as JSON.
  defp area_select_command(area_id, payload) do
    case Entities.scene_for_area_option(area_id, payload) do
      %Scene{} = scene ->
        {:select, scene, []}

      nil ->
        cond do
          json_payload?(payload) -> json_area_select_command(area_id, payload)
          Messages.no_scene_option?(payload) -> {:clear, []}
          true -> :unknown_option
        end
    end
  end

  defp json_area_select_command(area_id, payload) do
    case Jason.decode(payload) do
      {:ok, %{"option" => option_label, "transition_ms" => duration_ms}}
      when is_binary(option_label) ->
        case transition_opts(duration_ms) do
          {:ok, opts} -> area_select_option(area_id, option_label, opts)
          :error -> :error
        end

      _ ->
        :error
    end
  end

  defp area_select_option(area_id, option_label, opts) do
    if Messages.no_scene_option?(option_label) do
      {:clear, opts}
    else
      case Entities.scene_for_area_option(area_id, option_label) do
        %Scene{} = scene -> {:select, scene, opts}
        nil -> :unknown_option
      end
    end
  end

  defp transition_opts(duration_ms) when is_integer(duration_ms) and duration_ms > 0 do
    if duration_ms <= TransitionPolicy.max_duration_ms(),
      do: {:ok, [transition_ms: duration_ms]},
      else: :error
  end

  defp transition_opts(_duration_ms), do: :error

  defp json_payload?(payload) do
    payload
    |> String.trim_leading()
    |> case do
      <<"{", _::binary>> -> true
      <<"[", _::binary>> -> true
      _ -> false
    end
  end

  defp log_invalid_command(kind, id, payload) do
    Logger.warning("HA export #{kind} command ignored id=#{id} payload=#{inspect(payload)}")
    :ok
  end

  defp log_invalid_command(kind, id, payload, reason) do
    Logger.warning(
      "HA export #{kind} command ignored id=#{id} reason=#{reason} payload=#{inspect(payload)}"
    )

    :ok
  end
end
