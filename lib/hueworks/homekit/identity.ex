defmodule Hueworks.HomeKit.Identity do
  @moduledoc """
  The HomeKit device ID, setup ID, and pairing code, generated once and stored beside the
  pairing data as `identity.json`.

  A fresh install gets random values. An install that already holds pairings when the
  file is first written keeps the values it used to derive from the instance name, so a
  paired bridge does not re-identify. Wiping the HomeKit data directory means a new
  identity and pairing again.
  """

  require Logger

  alias Hueworks.HomeKit.PairingState
  alias Hueworks.Instance

  @file_name "identity.json"

  @identifier_format ~r/\A([0-9A-F]{2}:){5}[0-9A-F]{2}\z/
  @setup_id_format ~r/\A[0-9A-Z]{4}\z/
  @pairing_code_format ~r/\A\d{3}-\d{2}-\d{3}\z/

  # From the HomeKit specification: setup codes Apple refuses.
  @trivial_codes ["12345678", "87654321" | Enum.map(0..9, &String.duplicate("#{&1}", 8))]

  @doc """
  Returns `%{identifier: _, setup_id: _, pairing_code: _}` for the data path, writing it
  the first time.

  A data path that cannot hold the file, a file that cannot be read (a dangling link
  included), or a file whose values are not an identity gives the derived values without
  writing, so the answer is the same on every call. When the pairing store cannot be read
  (another process has it open, such as a second first load), nothing is written: the call
  reads the file again, since the other caller may have written it, and asks again a few
  times (`@status_attempts`, `@status_retry_ms` apart). Only when the store stays busy and
  no file appears does it answer the derived values, and the next call with a readable
  store decides.
  """
  def load(data_path) when is_binary(data_path) do
    path = Path.join(data_path, @file_name)

    case File.read(path) do
      {:ok, contents} -> contents |> decode() |> or_derived(path)
      {:error, :enoent} -> if dangling_link?(path), do: derived(), else: create(data_path, path)
      {:error, _reason} -> derived()
    end
  end

  # At most this many reads of the pairing store, this far apart, before a busy store is
  # answered with the derived values. Bounded: a load waits at most about 100 ms more.
  @status_attempts 5
  @status_retry_ms 20

  defp create(data_path, path, attempts_left \\ @status_attempts) do
    case PairingState.configured_status(data_path) do
      {:ok, paired?} ->
        identity = if paired?, do: derived(), else: random()

        case persist(data_path, path, identity) do
          :ok -> identity
          :exists -> read_existing(path)
          :error -> derived()
        end

      # Never written from here: a paired install whose store is busy keeps the derived
      # values (BH-HK-9). The other caller holding the store may have written the file.
      :error ->
        case File.read(path) do
          {:ok, contents} ->
            contents |> decode() |> or_derived(path)

          {:error, _reason} when attempts_left > 1 ->
            Process.sleep(@status_retry_ms)
            create(data_path, path, attempts_left - 1)

          {:error, _reason} ->
            derived()
        end
    end
  end

  # Another caller linked its file into place first: read that one, once.
  defp read_existing(path) do
    case File.read(path) do
      {:ok, contents} -> contents |> decode() |> or_derived(path)
      {:error, _reason} -> derived()
    end
  end

  defp dangling_link?(path) do
    match?({:ok, %File.Stat{type: :symlink}}, File.lstat(path))
  end

  # Written to a private file first and then linked into place, so two callers racing on a
  # fresh data path agree on one identity and nobody reads a half-written file.
  defp persist(data_path, path, identity) do
    temp = "#{path}.#{System.unique_integer([:positive])}.tmp"

    with :ok <- File.mkdir_p(data_path),
         :ok <- File.write(temp, encode(identity)) do
      result =
        case File.ln(temp, path) do
          :ok -> :ok
          {:error, :eexist} -> :exists
          {:error, _reason} -> rename(temp, path)
        end

      File.rm(temp)
      result
    else
      _error ->
        File.rm(temp)
        :error
    end
  end

  # A file system without hard links: last writer wins.
  defp rename(temp, path) do
    case File.rename(temp, path) do
      :ok -> :ok
      {:error, _reason} -> :error
    end
  end

  defp encode(identity) do
    identity
    |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
    |> Jason.encode!(pretty: true)
  end

  defp decode(contents) do
    case Jason.decode(contents) do
      {:ok, %{"identifier" => identifier, "setup_id" => setup_id, "pairing_code" => code}}
      when is_binary(identifier) and is_binary(setup_id) and is_binary(code) ->
        if identifier =~ @identifier_format and setup_id =~ @setup_id_format and
             code =~ @pairing_code_format,
           do: {:ok, %{identifier: identifier, setup_id: setup_id, pairing_code: code}},
           else: :error

      _other ->
        :error
    end
  end

  defp or_derived({:ok, identity}, _path), do: identity

  # The file is left as it is: its old values may still be recoverable by hand.
  defp or_derived(:error, path) do
    Logger.warning(
      "HomeKit identity file #{path} does not hold a usable identity; using the values " <>
        "derived from the instance name. The file was not changed."
    )

    derived()
  end

  defp random do
    %{
      identifier: :crypto.strong_rand_bytes(6) |> device_id(),
      setup_id: :crypto.strong_rand_bytes(5) |> setup_id(),
      pairing_code: random_pairing_code()
    }
  end

  defp random_pairing_code do
    <<value::unsigned-32>> = :crypto.strong_rand_bytes(4)
    digits = value |> rem(100_000_000) |> Integer.to_string() |> String.pad_leading(8, "0")

    if digits in @trivial_codes, do: random_pairing_code(), else: format_pairing_code(digits)
  end

  # What every install derived from its instance name before identities were stored.
  defp derived do
    %{
      identifier: "identifier" |> digest() |> device_id(),
      setup_id: "setup" |> digest() |> setup_id(),
      pairing_code: derived_pairing_code()
    }
  end

  defp derived_pairing_code do
    "pairing-code"
    |> digest()
    |> :binary.bin_to_list()
    |> Enum.flat_map(fn byte -> Integer.digits(byte) end)
    |> Stream.cycle()
    |> Enum.take(8)
    |> Enum.join()
    |> format_pairing_code()
  end

  # The locally administered bit is set, as for any made-up MAC-style address.
  defp device_id(<<a, b, c, d, e, f, _rest::binary>>) do
    [Bitwise.bor(a, 0x02), b, c, d, e, f]
    |> Enum.map_join(":", &(&1 |> Integer.to_string(16) |> String.pad_leading(2, "0")))
    |> String.upcase()
  end

  defp setup_id(bytes) do
    bytes
    |> Base.encode32(case: :upper, padding: false)
    |> String.slice(0, 4)
  end

  defp format_pairing_code(<<a::binary-3, b::binary-2, c::binary-3>>), do: "#{a}-#{b}-#{c}"

  defp digest(label) do
    :crypto.hash(:sha256, "hueworks:homekit:#{Instance.slug()}:#{label}")
  end
end
