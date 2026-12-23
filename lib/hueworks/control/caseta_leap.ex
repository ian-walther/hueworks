defmodule Hueworks.Control.CasetaLeap do
  @moduledoc false

  require Logger

  alias Hueworks.Schemas.Bridge

  @bridge_port 8081

  def ssl_opts_for(%Bridge{} = bridge) do
    credentials = Bridge.credentials_struct(bridge)
    cert_path = credentials.cert_path
    key_path = credentials.key_path
    cacert_path = credentials.cacert_path

    if Enum.any?([cert_path, key_path, cacert_path], &invalid_credential?/1) do
      {:error, :missing_credentials}
    else
      {:ok,
       [
         certfile: cert_path,
         keyfile: key_path,
         cacertfile: cacert_path,
         # Lutron LEAP bridges use client cert auth with self-signed LAN certs.
         verify: :verify_none,
         versions: [:"tlsv1.2"]
       ]}
    end
  end

  def connect(%Bridge{} = bridge, ssl_module \\ :ssl) do
    with {:ok, ssl_opts} <- ssl_opts_for(bridge) do
      connect(bridge.host, ssl_opts, ssl_module)
    end
  end

  def connect(host, ssl_opts, ssl_module) do
    ssl_module.connect(String.to_charlist(host), @bridge_port, ssl_opts, 5000)
  end

  def set_socket_opts(ssl_module, socket, opts \\ [active: false, packet: :line]) do
    case ssl_module.setopts(socket, opts) do
      :ok -> :ok
      {:error, reason} -> {:error, {:ssl_setopts, reason}}
    end
  end

  def send_request(ssl_module, socket, payload) do
    case ssl_module.send(socket, Jason.encode!(payload) <> "\r\n") do
      :ok -> :ok
      {:error, reason} -> {:error, {:ssl_send, reason}}
    end
  end

  # Repeated writes to one zone share a URL. Never accept a late response
  # (or an unsolicited status update) as this request's acknowledgement.
  def exchange(ssl, socket, payload, timeout) do
    tag = "hw-" <> Integer.to_string(System.unique_integer([:positive]))
    payload = put_in(payload, ["Header", "ClientTag"], tag)
    url = get_in(payload, ["Header", "Url"])

    type =
      case payload["CommuniqueType"] do
        "CreateRequest" -> "CreateResponse"
        "ReadRequest" -> "ReadResponse"
      end

    with :ok <- send_request(ssl, socket, payload) do
      read_until_match(ssl, socket, {url, tag, type}, timeout, :status)
    end
  end

  def zone_statuses(%{"Body" => %{"ZoneStatuses" => zones}}) when is_list(zones),
    do: {:ok, zones}

  def zone_statuses(%{"Body" => %{"ZoneStatus" => zones}}) when is_list(zones), do: {:ok, zones}
  def zone_statuses(%{"Body" => %{"ZoneStatus" => zone}}) when is_map(zone), do: {:ok, [zone]}
  def zone_statuses(_), do: {:error, :invalid_response}

  def read_until_match(socket, url, timeout, mode) when mode in [:message, :status] do
    read_until_match(:ssl, socket, url, timeout, mode)
  end

  def read_until_match(ssl_module, socket, url, timeout, mode)
      when mode in [:message, :status] do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_read_until_match(ssl_module, socket, url, deadline, mode)
  end

  def decode_message(""), do: {:error, :empty}

  def decode_message(line) when is_binary(line) do
    case Jason.decode(line) do
      {:ok, decoded} -> {:ok, decoded}
      {:error, _reason} -> {:error, :invalid}
    end
  end

  def invalid_credential?(value) do
    not is_binary(value) or value == "" or value == "CHANGE_ME"
  end

  defp do_read_until_match(ssl_module, socket, expected, deadline, mode) do
    remaining = deadline - System.monotonic_time(:millisecond)

    with true <- remaining > 0,
         {:ok, data} <- ssl_module.recv(socket, 0, remaining) do
      data
      |> IO.iodata_to_binary()
      |> String.split("\r\n", trim: true)
      |> Enum.find_value(:continue, &match_line(&1, expected, mode))
      |> case do
        :continue -> do_read_until_match(ssl_module, socket, expected, deadline, mode)
        result -> result
      end
    else
      false -> {:error, :timeout}
      {:error, _} = error -> error
    end
  end

  defp match_line(line, {url, tag, type}, :status) do
    case decode_message(line) do
      {:ok,
       %{"Header" => %{"Url" => ^url, "ClientTag" => ^tag}, "CommuniqueType" => response} =
           decoded}
      when response in [type, "ExceptionResponse"] ->
        response_for_mode(decoded, line, :status)

      _ ->
        nil
    end
  end

  defp match_line(line, url, mode) do
    case decode_message(line) do
      {:ok, %{"Header" => %{"Url" => ^url}} = decoded} ->
        response_for_mode(decoded, line, mode)

      _ ->
        nil
    end
  end

  defp response_for_mode(decoded, _line, :message), do: {:ok, decoded}

  defp response_for_mode(%{"Header" => header}, line, :status) do
    case header["StatusCode"] do
      status when is_binary(status) ->
        Logger.debug("Caseta LEAP response: #{line}")

        if String.starts_with?(status, "2") do
          :ok
        else
          {:error, {:http_error, status, line}}
        end

      _ ->
        nil
    end
  end
end
