defmodule Hueworks.HomeKit.PairingState do
  @moduledoc false

  def paired?(data_path), do: paired_status(data_path) == {:ok, true}

  @doc """
  Whether the install is paired: `{:ok, boolean}`, or `:error` when the pairing store
  could not be read, for example because another process holds it open (CubDB locks the
  store). A caller that writes something permanent from the answer must not take `:error`
  for "not paired".
  """
  def paired_status(data_path) when is_binary(data_path) do
    cond do
      Process.whereis(HAP.AccessoryServerManager) ->
        {:ok, HAP.AccessoryServerManager.paired?() == true}

      Process.whereis(HAP.PersistentStorage) ->
        {:ok, HAP.PersistentStorage.get(:pairings, %{}) != %{}}

      true ->
        persisted_pairings_status(data_path)
    end
  catch
    :exit, _reason -> :error
  end

  def paired_status(_data_path), do: {:ok, false}

  @doc """
  `paired_status/1` of the configured pairing-state module
  (`:homekit_pairing_state_module`). A module that offers only `paired?/1`, such as a test
  stub, is taken at its word.
  """
  def configured_status(data_path) do
    module = Application.get_env(:hueworks, :homekit_pairing_state_module, __MODULE__)
    Code.ensure_loaded(module)

    if function_exported?(module, :paired_status, 1) do
      module.paired_status(data_path)
    else
      {:ok, module.paired?(data_path) == true}
    end
  end

  def clear_pairings(data_path) when is_binary(data_path) do
    cond do
      Process.whereis(HAP.AccessoryServerManager) ->
        clear_running_manager_pairings()

      Process.whereis(HAP.PersistentStorage) ->
        clear_running_storage_pairings()

      true ->
        clear_persisted_pairings(data_path)
    end
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  def clear_pairings(_data_path), do: {:ok, 0}

  defp clear_running_manager_pairings do
    pairings = HAP.AccessoryServerManager.controller_pairings()

    pairings
    |> Map.keys()
    |> Enum.each(&HAP.AccessoryServerManager.remove_controller_pairing/1)

    reload_discovery()
    {:ok, map_size(pairings)}
  end

  defp clear_running_storage_pairings do
    pairings = HAP.PersistentStorage.get(:pairings, %{})
    :ok = HAP.PersistentStorage.put(:pairings, %{})
    reload_discovery()
    {:ok, map_size(pairings)}
  end

  # `CubDB.start/1` does not link, so a data path that cannot be opened returns an error
  # instead of killing the caller with the exit signal. A store another process holds open
  # cannot be opened, so an error means "could not tell", not "not paired".
  defp persisted_pairings_status(data_path) do
    case CubDB.start(data_path) do
      {:ok, pid} ->
        try do
          {:ok, CubDB.get(pid, :pairings, %{}) != %{}}
        after
          CubDB.stop(pid)
        end

      _error ->
        :error
    end
  end

  defp clear_persisted_pairings(data_path) do
    case CubDB.start(data_path) do
      {:ok, pid} ->
        {pairings, result} =
          try do
            {CubDB.get(pid, :pairings, %{}), CubDB.put(pid, :pairings, %{})}
          after
            CubDB.stop(pid)
          end

        case result do
          :ok -> {:ok, map_size(pairings)}
          other -> {:error, other}
        end

      {:error, {:already_started, _pid}} ->
        {:error, :homekit_storage_in_use}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp reload_discovery do
    HAP.Discovery.reload()
  catch
    :exit, _reason -> :ok
  end
end
