defmodule Hueworks.ImportAreasShownNameTest do
  use Hueworks.DataCase, async: false

  alias Hueworks.Import.Areas, as: ImportAreas
  alias Hueworks.Repo
  alias Hueworks.Schemas.Area

  # Area names are unique by the name people see (BH-WEB2-10). An import that creates an
  # Area for a room must not trip that rule: a room whose name an existing Area shows,
  # under another hidden name, reuses that Area instead of failing the whole import.
  test "creating an Area for a room another Area shows reuses that Area" do
    shown = Repo.insert!(%Area{name: "Office", display_name: "Studio", metadata: %{}})

    assert ImportAreas.upsert(%{name: "Studio"}, %{action: "create"}) == shown.id
    assert Repo.aggregate(Area, :count) == 1
  end

  test "an Area whose hidden name matches is still the one reused" do
    hidden = Repo.insert!(%Area{name: "Studio", display_name: "Den", metadata: %{}})
    _shown = Repo.insert!(%Area{name: "Office", display_name: "Studio", metadata: %{}})

    assert ImportAreas.upsert(%{name: "Studio"}, %{action: "create"}) == hidden.id
  end
end
