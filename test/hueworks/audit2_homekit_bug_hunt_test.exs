defmodule Hueworks.Audit2HomeKitBugHuntTest do
  @moduledoc """
  Failing reproductions for open findings in planning/bug-hunt/01-findings.md, found while
  auditing the second fix run's HomeKit identity change. Excluded from the default run; use
  `mix test --only bug_hunt`.
  """

  use Hueworks.DataCase, async: false

  alias Hueworks.HomeKit.{Identity, PairingState}

  setup do
    previous_name = System.get_env("HUEWORKS_INSTANCE_NAME")
    previous_module = Application.fetch_env(:hueworks, :homekit_pairing_state_module)
    System.put_env("HUEWORKS_INSTANCE_NAME", "audit2-identity")
    Application.put_env(:hueworks, :homekit_pairing_state_module, PairingState)

    on_exit(fn ->
      if previous_name,
        do: System.put_env("HUEWORKS_INSTANCE_NAME", previous_name),
        else: System.delete_env("HUEWORKS_INSTANCE_NAME")

      case previous_module do
        {:ok, module} -> Application.put_env(:hueworks, :homekit_pairing_state_module, module)
        :error -> Application.delete_env(:hueworks, :homekit_pairing_state_module)
      end
    end)

    :ok
  end

  # `Identity.load/1` asks the pairing store whether the install is paired before it writes
  # `identity.json`. Since BH-HK-9 a store that cannot be opened answers "could not tell",
  # and the call is answered the derived values without writing. Two first loads at once (the
  # bridge building its configuration and a page showing the pairing code) open the same
  # store: one of them finds it held by the other, so it is answered the derived identity
  # while the other writes a random one. Before BH-HK-9 both wrote and settled on one file.
  test "two first loads on a fresh unpaired install are both answered the identity that is stored" do
    rounds = 10

    disagreements =
      for round <- 1..rounds, reduce: [] do
        acc ->
          path =
            Path.join(
              System.tmp_dir!(),
              "audit2-hk12-#{round}-#{System.unique_integer([:positive])}"
            )

          on_exit(fn -> File.rm_rf(path) end)

          # An empty pairing store, as HAP leaves on a fresh install.
          {:ok, db} = CubDB.start_link(path)
          :ok = CubDB.stop(db)

          tasks =
            for _caller <- 1..2 do
              Task.async(fn ->
                receive do
                  :go -> Identity.load(path)
                end
              end)
            end

          Enum.each(tasks, &send(&1.pid, :go))
          answers = Task.await_many(tasks, 5_000)
          stored = Identity.load(path)

          # Control: a load by itself is answered what the file holds.
          assert Identity.load(path) == stored

          if Enum.all?(answers, &(&1 == stored)), do: acc, else: [{answers, stored} | acc]
      end

    assert disagreements == [],
           "in #{length(disagreements)} of #{rounds} rounds a caller was answered an identity " <>
             "other than the stored one; first: #{inspect(List.last(disagreements))}"
  end
end
