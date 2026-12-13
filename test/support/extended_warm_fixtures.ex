defmodule Hueworks.ExtendedWarmFixtures do
  @moduledoc false

  alias Hueworks.Kelvin.ExtendedWarm
  alias Hueworks.Repo
  alias Hueworks.Schemas.ExtendedWarmProfile

  def warm_profile_attrs(min_kelvin \\ 2000, crossover_kelvin \\ 2700) do
    ExtendedWarm.defaults()
    |> Map.merge(%{
      name: "Warm #{min_kelvin}-#{crossover_kelvin}K",
      min_kelvin: min_kelvin,
      crossover_kelvin: crossover_kelvin
    })
  end

  def warm_profile(min_kelvin \\ 2000, crossover_kelvin \\ 2700) do
    struct!(ExtendedWarmProfile, warm_profile_attrs(min_kelvin, crossover_kelvin))
  end

  def insert_warm_profile!(min_kelvin \\ 2000, crossover_kelvin \\ 2700) do
    %ExtendedWarmProfile{}
    |> ExtendedWarmProfile.changeset(warm_profile_attrs(min_kelvin, crossover_kelvin))
    |> Repo.insert!()
  end
end
