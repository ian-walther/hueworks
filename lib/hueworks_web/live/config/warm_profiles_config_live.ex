defmodule HueworksWeb.WarmProfilesConfigLive do
  use Phoenix.LiveView

  import HueworksWeb.Notices
  import HueworksWeb.WarmProfileComponents

  alias Hueworks.ExtendedWarmProfiles
  alias Hueworks.Util

  def mount(_params, _session, socket) do
    {:ok, assign(socket, profiles: ExtendedWarmProfiles.list_profiles_with_assignments())}
  end

  def handle_event("duplicate_profile", %{"id" => id}, socket) do
    case ExtendedWarmProfiles.duplicate_profile(Util.parse_id(id)) do
      {:ok, profile} ->
        {:noreply,
         socket
         |> put_notice(:info, "Duplicated as #{profile.name}.")
         |> push_navigate(to: "/config/warm-profiles/#{profile.id}/edit")}

      {:error, _reason} ->
        {:noreply, put_notice(socket, :error, "Unable to duplicate warm profile.")}
    end
  end

  def handle_event("delete_profile", %{"id" => id}, socket) do
    profile_id = Util.parse_id(id)

    case ExtendedWarmProfiles.delete_profile(profile_id) do
      {:ok, profile} ->
        {:noreply,
         socket
         |> assign(profiles: ExtendedWarmProfiles.list_profiles_with_assignments())
         |> put_notice(:info, "Deleted #{profile.name}.")}

      {:error, :in_use} ->
        names = profile_id |> ExtendedWarmProfiles.assignments() |> assignment_names()

        {:noreply,
         put_notice(socket, :error, "Reassign these before deleting the profile: #{names}.")}

      {:error, _reason} ->
        {:noreply, put_notice(socket, :error, "Unable to delete warm profile.")}
    end
  end
end
