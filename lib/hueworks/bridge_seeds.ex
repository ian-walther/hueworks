defmodule Hueworks.BridgeSeeds do
  @moduledoc """
  Loads bridge seed definitions from a JSON file and upserts them into the database.
  """

  alias Hueworks.Control.BridgeCredentialsCache
  alias Hueworks.Repo
  alias Hueworks.Schemas.Bridge
  alias Hueworks.Schemas.Bridge.Credentials

  @default_path "secrets.json"

  def default_path do
    System.get_env("BRIDGE_SECRETS_PATH") || @default_path
  end

  def load_from_file(path \\ default_path()) when is_binary(path) do
    with {:ok, entries} <- load_entries(path) do
      {:ok, Enum.map(entries, fn {bridge, _raw} -> bridge end)}
    end
  end

  def seed_from_file(path \\ default_path()) when is_binary(path) do
    with {:ok, entries} <- load_entries(path) do
      Repo.transaction(fn ->
        Enum.reduce_while(entries, 0, fn {attrs, raw}, count ->
          case upsert_bridge(attrs, raw) do
            {:ok, _bridge} ->
              {:cont, count + 1}

            {:error, changeset} ->
              Repo.rollback({:invalid_bridge, seed_entry_summary(attrs), error_map(changeset)})
          end
        end)
      end)
      |> case do
        {:ok, count} -> {:ok, count}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  # Each normalized bridge paired with the raw entry it came from, so an upsert can tell
  # which keys the file stated.
  defp load_entries(path) do
    with {:ok, body} <- File.read(path),
         {:ok, decoded} <- Jason.decode(body),
         {:ok, entries} <- normalize_root(decoded) do
      {:ok, entries}
    else
      {:error, %Jason.DecodeError{} = error} ->
        {:error, {:invalid_json, path, Exception.message(error)}}

      {:error, :enoent} ->
        {:error, {:missing_file, path}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp seed_entry_summary(attrs), do: Map.take(attrs, [:type, :name, :host])

  defp error_map(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {message, opts} ->
      Enum.reduce(opts, message, fn {key, value}, acc ->
        String.replace(acc, "%{#{key}}", fn _ -> to_string(value) end)
      end)
    end)
  end

  defp normalize_root(%{"bridges" => bridges}) when is_list(bridges) do
    bridges
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {entry, index}, {:ok, acc} ->
      case normalize_bridge(entry) do
        {:ok, bridge} -> {:cont, {:ok, [{bridge, entry} | acc]}}
        {:error, reason} -> {:halt, {:error, {:invalid_bridge_entry, index, reason}}}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp normalize_root(%{}), do: {:error, {:invalid_shape, "expected top-level \"bridges\" list"}}
  defp normalize_root(_), do: {:error, {:invalid_shape, "expected JSON object"}}

  defp normalize_bridge(%{} = attrs) do
    with {:ok, type} <- normalize_type(Map.get(attrs, "type")),
         {:ok, name} <- normalize_string_field(attrs, "name"),
         {:ok, host} <- normalize_string_field(attrs, "host"),
         {:ok, credentials} <- normalize_credentials(Map.get(attrs, "credentials")),
         :ok <- check_credential_keys(type, credentials) do
      {:ok,
       %{
         type: type,
         name: name,
         host: host,
         credentials: credentials,
         enabled: normalize_boolean(Map.get(attrs, "enabled"), true),
         import_complete: normalize_boolean(Map.get(attrs, "import_complete"), false)
       }}
    end
  end

  defp normalize_bridge(_), do: {:error, "expected bridge entry object"}

  defp normalize_type("hue"), do: {:ok, :hue}
  defp normalize_type("caseta"), do: {:ok, :caseta}
  defp normalize_type("ha"), do: {:ok, :ha}
  defp normalize_type("z2m"), do: {:ok, :z2m}

  defp normalize_type(value), do: {:error, "unsupported bridge type #{inspect(value)}"}

  defp normalize_string_field(attrs, key) do
    value =
      attrs
      |> Map.get(key)
      |> case do
        value when is_binary(value) -> String.trim(value)
        other -> other
      end

    if is_binary(value) and value != "" do
      {:ok, value}
    else
      {:error, "missing #{key}"}
    end
  end

  defp normalize_credentials(credentials)
       when is_map(credentials) and map_size(credentials) > 0 do
    {:ok, stringify_keys(credentials)}
  end

  defp normalize_credentials(_), do: {:error, "credentials must be a non-empty object"}

  defp check_credential_keys(type, credentials) do
    allowed = type |> Credentials.fields_for() |> Enum.map(&Atom.to_string/1)

    credentials
    |> Map.keys()
    |> Enum.reject(&(&1 in allowed))
    |> Enum.sort()
    |> case do
      [] -> :ok
      unknown -> {:error, "unknown #{type} credential keys: #{Enum.join(unknown, ", ")}"}
    end
  end

  defp normalize_boolean(value, _default) when is_boolean(value), do: value
  defp normalize_boolean(nil, default), do: default
  defp normalize_boolean(_value, default), do: default

  defp stringify_keys(map) when is_map(map) do
    Map.new(map, fn {key, value} ->
      {
        to_string(key),
        if(is_map(value), do: stringify_keys(value), else: value)
      }
    end)
  end

  defp upsert_bridge(attrs, raw) do
    attrs = seeded_credentials(attrs)

    case Repo.get_by(Bridge, type: attrs.type, host: attrs.host) do
      nil ->
        %Bridge{}
        |> Bridge.changeset(attrs)
        |> Repo.insert()

      bridge ->
        bridge
        |> Bridge.changeset(attrs |> without_blank_token() |> stated_flags(raw))
        |> Repo.update()
        |> tap(&invalidate_cached_credentials/1)
    end
  end

  # A bridge that already exists keeps the flags the entry does not state; a new one takes
  # the loader's defaults.
  defp stated_flags(attrs, raw) do
    Enum.reduce([:enabled, :import_complete], attrs, fn key, acc ->
      if is_boolean(Map.get(raw, Atom.to_string(key))), do: acc, else: Map.delete(acc, key)
    end)
  end

  # A seeded Home Assistant token is a manual credential: it replaces a browser sign-in,
  # whose stored tokens would otherwise keep being used ahead of it. Only a non-blank token
  # is stated, and an entry that also says `"auth_type": "manual"` means the same thing.
  # An entry naming another auth type is left as it is.
  defp seeded_credentials(%{type: :ha, credentials: credentials} = attrs) do
    if stated_token?(credentials["token"]) and credentials["auth_type"] in [nil, "manual"] do
      manual =
        Map.merge(credentials, %{
          "auth_type" => "manual",
          "access_token" => nil,
          "refresh_token" => nil,
          "expires_at" => nil,
          "client_id" => nil,
          "auth_status" => nil
        })

      %{attrs | credentials: manual}
    else
      attrs
    end
  end

  defp seeded_credentials(attrs), do: attrs

  # On an existing Home Assistant bridge a blank or null token states nothing, so the
  # stored credential (a browser sign-in included) is left as it is.
  defp without_blank_token(%{type: :ha, credentials: %{"token" => token} = credentials} = attrs) do
    if stated_token?(token),
      do: attrs,
      else: %{attrs | credentials: Map.delete(credentials, "token")}
  end

  defp without_blank_token(attrs), do: attrs

  defp stated_token?(token), do: is_binary(token) and String.trim(token) != ""

  # A running app may hold the old credentials or `enabled` flag for a few seconds.
  defp invalidate_cached_credentials({:ok, %Bridge{id: id, type: type}}),
    do: BridgeCredentialsCache.invalidate(type, id)

  defp invalidate_cached_credentials(_result), do: :ok
end
