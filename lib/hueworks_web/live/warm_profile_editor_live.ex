defmodule HueworksWeb.WarmProfileEditorLive do
  use Phoenix.LiveView

  import HueworksWeb.WarmProfileComponents

  alias Hueworks.ExtendedWarmProfiles
  alias Hueworks.Kelvin
  alias Hueworks.Kelvin.ExtendedWarm
  alias Hueworks.Schemas.ExtendedWarmProfile
  alias Hueworks.Util

  @sample_steps 6

  @field_labels %{
    "name" => "Name",
    "min_kelvin" => "Warmest Kelvin",
    "crossover_kelvin" => "Crossover Kelvin",
    "warm_x" => "Warm-end x",
    "warm_y" => "Warm-end y",
    "crossover_x" => "Crossover x",
    "crossover_y" => "Crossover y",
    "bend" => "Bend"
  }

  def mount(_params, _session, socket), do: {:ok, socket}

  def handle_params(params, _uri, socket) do
    case socket.assigns.live_action do
      :new ->
        {:noreply,
         assign_profile(socket, %ExtendedWarmProfile{}, ExtendedWarmProfiles.new_profile_attrs())}

      :edit ->
        load_profile(socket, Util.parse_id(params["id"]))
    end
  end

  defp load_profile(socket, id) do
    case ExtendedWarmProfiles.get_profile(id) do
      nil ->
        {:noreply,
         socket
         |> put_flash(:error, "Warm profile not found.")
         |> push_navigate(to: "/config/warm-profiles")}

      profile ->
        {:noreply, assign_profile(socket, profile, profile)}
    end
  end

  def handle_event("reload", _, socket), do: load_profile(socket, socket.assigns.profile.id)

  def handle_event("update_form", %{"profile" => params}, socket) do
    {:noreply, assign_form(socket, params)}
  end

  def handle_event("save", %{"profile" => params}, socket) do
    case save(socket.assigns, params) do
      {:created, profile} ->
        {:noreply,
         socket
         |> put_flash(:info, "Created #{profile.name}.")
         |> push_navigate(to: "/config/warm-profiles/#{profile.id}/edit")}

      {:updated, profile} ->
        scope = saved_scope(socket.assigns.assignments)

        {:noreply,
         socket
         |> assign_profile(profile, profile)
         |> put_flash(:info, "Saved #{profile.name}. #{scope}")}

      {:error, :stale} ->
        {:noreply, socket |> assign_form(params) |> assign(stale: true)}

      {:error, changeset} ->
        {:noreply, socket |> assign_form(params, changeset) |> assign(submitted: true)}
    end
  end

  def handle_event("revert", _params, socket) do
    {:noreply, socket |> assign(submitted: false) |> assign_form(socket.assigns.saved_params)}
  end

  def handle_event("duplicate", _params, socket) do
    case ExtendedWarmProfiles.duplicate_profile(socket.assigns.profile.id) do
      {:ok, copy} ->
        {:noreply,
         socket
         |> put_flash(
           :info,
           "Duplicated as #{copy.name}. Assign it from Lights to tune one fixture."
         )
         |> push_navigate(to: "/config/warm-profiles/#{copy.id}/edit")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Unable to duplicate warm profile.")}
    end
  end

  def error_messages(changeset) do
    changeset
    |> Util.changeset_errors()
    |> Enum.map(fn {field, message} -> "#{Map.get(@field_labels, field, field)} #{message}" end)
  end

  defp save(%{profile: %{id: nil}}, params) do
    case ExtendedWarmProfiles.create_profile(params) do
      {:ok, profile} -> {:created, profile}
      error -> error
    end
  end

  defp save(%{profile: profile, assignments: assignments}, params) do
    case ExtendedWarmProfiles.update_profile(profile, params, assignments) do
      {:ok, profile} -> {:updated, profile}
      error -> error
    end
  end

  defp saved_scope(%{lights: [], groups: []}), do: ""
  defp saved_scope(assignments), do: "Applied to #{assignment_names(assignments)}."

  defp assign_profile(socket, profile, attrs) do
    params = form_params(attrs)

    socket
    |> assign(
      page_title: if(profile.id, do: "Edit Warm Profile", else: "New Warm Profile"),
      profile: profile,
      saved_params: params,
      submitted: false,
      stale: false,
      assignments:
        if(profile.id,
          do: ExtendedWarmProfiles.assignments(profile.id),
          else: %{lights: [], groups: []}
        )
    )
    |> assign_form(params)
  end

  defp assign_form(socket, params) do
    assign_form(
      socket,
      params,
      ExtendedWarmProfiles.change_profile(socket.assigns.profile, params)
    )
  end

  defp assign_form(socket, params, changeset) do
    assign(socket,
      params: params,
      changeset: changeset,
      dirty: params != socket.assigns.saved_params,
      samples: samples(changeset, socket.assigns.profile),
      fit_notes: fit_notes(changeset, socket.assigns.assignments)
    )
  end

  defp fit_notes(%{valid?: false}, _), do: []

  defp fit_notes(changeset, %{lights: lights, groups: groups}) do
    profile = Ecto.Changeset.apply_changes(changeset)

    Enum.flat_map(lights ++ groups, fn entity ->
      {floor, ceiling} = Kelvin.native_range(entity)
      name = entity.display_name || entity.name

      cond do
        not Kelvin.profile_supported?(entity) ->
          ["#{name}: profile inactive until color and temperature are supported."]

        floor > profile.crossover_kelvin ->
          ["#{name}: the curve stretches to #{floor}K where native temperature begins."]

        profile.min_kelvin > ceiling ->
          ["#{name}: the entire band is above its range."]

        floor < profile.min_kelvin ->
          ["#{name}: native temperature below #{profile.min_kelvin}K, down to #{floor}K."]

        true ->
          []
      end
    end)
  end

  defp form_params(attrs) do
    Map.new(ExtendedWarmProfile.fields(), fn field ->
      {Atom.to_string(field), format_value(Map.get(attrs, field))}
    end)
  end

  defp format_value(value) when is_float(value), do: Float.to_string(value)
  defp format_value(value) when is_integer(value), do: Integer.to_string(value)
  defp format_value(nil), do: ""
  defp format_value(value), do: to_string(value)

  # What the edited curve sends across its band, beside what the saved profile
  # sends at the same Kelvin while edits are pending. The name does not affect
  # the curve, so a missing one does not hide the preview.
  defp samples(changeset, saved) do
    if Keyword.delete(changeset.errors, :name) == [] do
      sample_rows(changeset, saved)
    else
      []
    end
  end

  defp sample_rows(changeset, saved) do
    edited = Ecto.Changeset.apply_changes(changeset)
    band = edited.crossover_kelvin - edited.min_kelvin
    compare? = not is_nil(saved.id) and changeset.changes != %{}

    0..(@sample_steps - 1)
    |> Enum.map(&(edited.min_kelvin + round(&1 * band / @sample_steps)))
    |> Kernel.++([edited.crossover_kelvin - 1])
    |> Enum.map(fn kelvin ->
      %{
        kelvin: kelvin,
        xy: ExtendedWarm.xy(edited, kelvin),
        saved: if(compare?, do: saved_command(saved, kelvin))
      }
    end)
  end

  defp saved_command(saved, kelvin) do
    cond do
      kelvin < saved.min_kelvin -> :below_band
      kelvin >= saved.crossover_kelvin -> :native
      true -> ExtendedWarm.xy(saved, kelvin)
    end
  end
end
