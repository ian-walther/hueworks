defmodule HueworksWeb.BridgeReimportLive do
  use Phoenix.LiveView

  import Ecto.Query, only: [from: 2]
  import HueworksWeb.Notices

  alias Hueworks.Bridges
  alias Hueworks.Import

  alias Hueworks.Import.{
    ApplyError,
    DestructiveReview,
    Normalize,
    NormalizeFromDb,
    ReimportPlan,
    ReimportReview,
    ReviewPlan
  }

  alias Hueworks.Repo
  alias Hueworks.Schemas.{Bridge, Group, Light, Area}

  def mount(%{"id" => id}, _session, socket) do
    bridge = Repo.get!(Bridge, id)

    if Bridges.imported?(bridge) do
      if connected?(socket), do: send(self(), :import_configuration)

      {:ok,
       assign(socket,
         bridge: bridge,
         bridge_import: nil,
         import_status: :loading,
         import_error: nil,
         normalized_import: nil,
         normalized_db: nil,
         reimport: nil,
         plan: nil,
         review: nil,
         completion_summary: nil,
         destructive_preview: [],
         destructive_confirmation: [],
         areas: list_areas()
       )}
    else
      {:ok, redirect(socket, to: "/config/bridges/#{bridge.id}/import")}
    end
  end

  def handle_event(
        "set_entity_resolution",
        %{"type" => type, "source_id" => source_id, "resolution" => resolution},
        socket
      ) do
    plan =
      socket.assigns.plan
      |> ReviewPlan.put_entity_resolution(type, source_id, resolution)
      |> sync_created_areas(socket.assigns.reimport.plan, socket.assigns.normalized_import)

    {:noreply, assign_review(socket, plan)}
  end

  def handle_event(
        "set_entity_area",
        %{"type" => type, "source_id" => source_id, "target_area_id" => target_area_id},
        socket
      ) do
    plan =
      socket.assigns.plan
      |> put_entity_destination(type, source_id, target_area_id)
      |> sync_created_areas(socket.assigns.reimport.plan, socket.assigns.normalized_import)

    {:noreply, assign_review(socket, plan)}
  end

  def handle_event(
        "bulk_resolution",
        %{"status" => status, "resolution" => resolution},
        socket
      ) do
    plan =
      ReviewPlan.apply_bulk_resolution(
        socket.assigns.plan,
        socket.assigns.reimport.statuses,
        status,
        resolution
      )
      |> sync_created_areas(socket.assigns.reimport.plan, socket.assigns.normalized_import)

    {:noreply, assign_review(socket, plan)}
  end

  def handle_event("import_configuration", _params, socket) do
    {:noreply, start_import(socket)}
  end

  def handle_event("apply_reimport", params, socket) do
    confirmed? = Map.get(params, "confirmed") == "true"

    case destructive_confirmation(socket, confirmed?) do
      {:confirm, confirmation} ->
        {:noreply, assign(socket, destructive_confirmation: confirmation)}

      :apply ->
        apply_reimport(socket)
    end
  end

  def handle_event("cancel_destructive_confirmation", _params, socket) do
    {:noreply, assign(socket, destructive_confirmation: [])}
  end

  def handle_info(:import_configuration, socket) do
    {:noreply, start_import(socket)}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  def resolution_options(:new),
    do: [{"Do Not Import", "do_not_import"}, {"Import", "import"}]

  def resolution_options(:duplicate) do
    [
      {"Import hidden duplicate", "import_hidden_duplicate"},
      {"Import as real entity", "import_real"},
      {"Do Not Import", "do_not_import"}
    ]
  end

  def resolution_options(:missing),
    do: [{"Keep", "keep"}, {"Disable", "disable"}, {"Delete", "delete"}]

  def resolution_options(:ambiguous_identity),
    do: [{"Keep separate", "keep_separate"}, {"Same light", "same_entity"}]

  def resolution_options(_status), do: []

  def resolution_options(:ambiguous_identity, :group),
    do: [{"Keep separate", "keep_separate"}, {"Same group", "same_entity"}]

  def resolution_options(status, _type), do: resolution_options(status)

  # "Same light"/"Same group" refreshes the stored row holding the item's source ID, and is
  # offered only where the review found the identity rule allows it: that row's own key is
  # the only conflict (`EntityMatch.same_entity_allowed/3`). "Delete old light"/"Delete old
  # group" deletes that stored row, so the bridge's entity is offered as new on the next
  # reimport; it is offered where the plan recorded the row's key (`old_row_deletable?`).
  def item_resolution_options(%{status: status, type: type} = item) do
    status
    |> resolution_options(type)
    |> Enum.reject(fn {_label, value} ->
      value == "same_entity" and not Map.get(item, :same_entity_allowed?, false)
    end)
    |> Kernel.++(old_row_delete_option(item))
  end

  defp old_row_delete_option(%{status: :ambiguous_identity, old_row_deletable?: true} = item),
    do: [{"Delete old #{String.downcase(item.type_label)}", "delete"}]

  defp old_row_delete_option(_item), do: []

  def status_label(:new), do: "New"
  def status_label(:duplicate), do: "Possible duplicate"
  def status_label(:ambiguous_identity), do: "Identity needs review"
  def status_label(:missing), do: "Removed upstream"
  def status_label(status), do: status |> to_string() |> String.replace("_", " ")

  def review_attention?(summary) do
    Enum.any?([:removed, :new, :automatic_updates, :membership_warnings], fn key ->
      Map.get(summary, key, 0) > 0
    end)
  end

  def format_review_value(nil), do: "Not reported"
  def format_review_value(true), do: "Yes"
  def format_review_value(false), do: "No"
  def format_review_value(value) when is_binary(value), do: value
  def format_review_value(value) when is_number(value), do: to_string(value)
  def format_review_value(value) when is_atom(value), do: to_string(value)

  def format_review_value(value) when is_list(value) do
    case value do
      [] -> "None"
      values -> Enum.map_join(values, ", ", &format_review_value/1)
    end
  end

  def format_review_value(value) when is_map(value) do
    value
    |> Jason.encode!()
    |> truncate(140)
  end

  def format_review_value(value), do: inspect(value)

  def destructive_preview(items, type, source_id) do
    Enum.find(items, fn item -> item.type == type and item.source_id == source_id end)
  end

  def create_area_value(reimport_plan, incoming) when is_map(incoming) do
    area_source_id =
      incoming
      |> Normalize.fetch(:area_source_id)
      |> Normalize.normalize_source_id()

    if is_binary(area_source_id) and
         ReviewPlan.area_action(reimport_plan, area_source_id) == "skip" do
      "bridge_area:#{area_source_id}"
    end
  end

  def create_area_value(_reimport_plan, _incoming), do: nil

  defp start_import(socket) do
    case pipeline_module().create_import(socket.assigns.bridge) do
      {:ok, bridge_import} ->
        normalized_import = bridge_import.normalized_blob
        normalized_db = NormalizeFromDb.normalize(socket.assigns.bridge)

        reimport =
          ReimportPlan.build(normalized_import, normalized_db, socket.assigns.areas)

        socket
        |> assign(
          bridge_import: bridge_import,
          import_status: :ready,
          import_error: nil,
          normalized_import: normalized_import,
          normalized_db: normalized_db,
          reimport: reimport
        )
        |> assign_review(reimport.plan)

      {:error, message} ->
        socket
        |> assign(import_status: :error, import_error: message)
        |> put_notice(:error, message)
    end
  end

  defp assign_review(socket, plan) do
    review =
      ReimportReview.build(
        socket.assigns.bridge,
        socket.assigns.normalized_import,
        socket.assigns.reimport,
        plan,
        current_lights(socket.assigns.bridge.id),
        current_groups(socket.assigns.bridge.id),
        socket.assigns.areas
      )

    assign(socket,
      plan: plan,
      review: review,
      destructive_preview: DestructiveReview.summarize(socket.assigns.bridge, plan),
      destructive_confirmation: []
    )
  end

  defp put_entity_destination(plan, type, source_id, "bridge_area:" <> _area_source_id),
    do: ReviewPlan.put_entity_area(plan, type, source_id, "bridge_area")

  defp put_entity_destination(plan, type, source_id, target_area_id) do
    ReviewPlan.put_entity_area(plan, type, source_id, target_area_id)
  end

  defp list_areas, do: Repo.all(from(r in Area, order_by: [asc: r.name]))

  defp sync_created_areas(plan, base_plan, normalized_import) do
    base_plan
    |> Normalize.fetch(:areas)
    |> Kernel.||(%{})
    |> Enum.reduce(plan, fn {area_source_id, area_plan}, acc ->
      if Normalize.fetch(area_plan, :action) == "skip" do
        action =
          if bridge_area_targeted?(acc, normalized_import, area_source_id),
            do: "create",
            else: "skip"

        ReviewPlan.put_area(acc, area_source_id, %{
          "action" => action,
          "target_area_id" => nil
        })
      else
        acc
      end
    end)
  end

  defp bridge_area_targeted?(plan, normalized_import, area_source_id) do
    Enum.any?([:lights, :groups], fn type ->
      normalized_import
      |> Normalize.fetch(type)
      |> Kernel.||([])
      |> Enum.any?(fn entity ->
        source_id = entity |> Normalize.fetch(:source_id) |> Normalize.normalize_source_id()

        entity_area_source_id =
          entity
          |> Normalize.fetch(:area_source_id)
          |> Normalize.normalize_source_id()

        entity_area_source_id == area_source_id and
          ReviewPlan.selected?(plan, type, source_id) and
          ReviewPlan.entity_target_area(plan, type, source_id) == "bridge_area"
      end)
    end)
  end

  defp apply_reimport(socket) do
    case Import.apply_review(
           socket.assigns.bridge,
           socket.assigns.bridge_import,
           socket.assigns.normalized_import,
           socket.assigns.plan
         ) do
      {:ok, %{bridge: bridge}} ->
        transaction = socket.assigns.review.transaction

        message =
          "Bridge changes applied: #{transaction.import} imported, #{transaction.disable} disabled, #{transaction.delete} deleted, #{transaction.automatic_updates} automatically refreshed."

        {:noreply,
         socket
         |> assign(
           bridge: bridge,
           import_status: :applied,
           review: nil,
           completion_summary: transaction,
           destructive_confirmation: []
         )
         |> put_notice(:info, message)}

      {:error, reason} ->
        {:noreply, handle_apply_error(socket, reason)}
    end
  end

  defp destructive_confirmation(socket, false) do
    case DestructiveReview.summarize(socket.assigns.bridge, socket.assigns.plan) do
      [] -> :apply
      confirmation -> {:confirm, confirmation}
    end
  end

  defp destructive_confirmation(_socket, true), do: :apply

  defp handle_apply_error(socket, reason) do
    message = apply_error_message(reason)

    socket
    |> maybe_refresh_stale_review(reason)
    |> assign(import_status: :error, import_error: message)
    |> put_notice(:error, message)
  end

  # The review is rebuilt from the database as it is now, its Areas included: an Area
  # deleted or renamed in another tab is what made the apply out of date, and keeping the
  # list read at mount would prefill the same stale target again.
  defp maybe_refresh_stale_review(socket, reason) do
    if stale_review_reason?(reason) do
      areas = list_areas()
      normalized_db = NormalizeFromDb.normalize(socket.assigns.bridge)
      reimport = ReimportPlan.build(socket.assigns.normalized_import, normalized_db, areas)

      socket
      |> assign(areas: areas, normalized_db: normalized_db, reimport: reimport)
      |> assign_review(reimport.plan)
    else
      socket
    end
  end

  defp stale_review_reason?({:duplicate_classification_changed, _type, _source_id}), do: true
  defp stale_review_reason?({:invalid_duplicate, _type, _source_id}), do: true
  defp stale_review_reason?({:stale_resolution, _type, _source_id}), do: true
  defp stale_review_reason?(_reason), do: false

  defp apply_error_message({:duplicate_classification_changed, type, source_id}) do
    ApplyError.message({:duplicate_classification_changed, type, source_id})
  end

  defp apply_error_message({:invalid_duplicate, type, source_id}) do
    ApplyError.message({:invalid_duplicate, type, source_id})
  end

  defp apply_error_message({:stale_resolution, type, source_id}) do
    ApplyError.message({:stale_resolution, type, source_id})
  end

  defp apply_error_message(reason), do: ApplyError.message(reason)

  defp current_lights(bridge_id) do
    Repo.all(
      from(l in Light,
        where: l.bridge_id == ^bridge_id,
        preload: [:area]
      )
    )
  end

  defp current_groups(bridge_id) do
    Repo.all(
      from(g in Group,
        where: g.bridge_id == ^bridge_id,
        preload: [:area, :lights]
      )
    )
  end

  defp pipeline_module do
    Application.get_env(:hueworks, :import_pipeline, Hueworks.Import.Pipeline)
  end

  defp truncate(value, max) do
    if String.length(value) <= max, do: value, else: String.slice(value, 0, max) <> "..."
  end
end
