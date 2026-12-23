defmodule HueworksWeb.LightsLive.EntityCard do
  @moduledoc false

  # One light or group card on the Lights page. Each card is its own component, handed only
  # its entity and that entity's display state, so a state report for one light re-renders
  # and sends that card alone instead of the changing parts of every card on the page.
  #
  # The card's controls send their events to the page (no `phx-target`), as they did before
  # the cards were components.

  use Phoenix.LiveComponent

  alias Hueworks.Util

  # Assigns: `target_type` (:light or :group), `entity`, `state` (its display state map),
  # `area_name`, and `locked` (manual adjustment is read-only while a scene is active).
  @impl true
  def render(assigns) do
    available =
      assigns.target_type != :group or
        Hueworks.Import.GroupCompleteness.complete?(assigns.entity.metadata)

    assigns = assign(assigns, :available, available)

    ~H"""
    <article class="hw-card hw-entity-card" id={"#{@target_type}-#{@entity.id}"}>
      <div class="hw-entity-card-header">
        <div>
          <div class="hw-title-row">
            <h3><%= Util.display_name(@entity) %></h3>
            <button
              type="button"
              class="hw-edit-button"
              phx-click="open_edit"
              phx-value-type={@target_type}
              phx-value-id={@entity.id}
              aria-label={"Edit #{@target_type} name"}
            >
              <svg viewBox="0 0 24 24" aria-hidden="true" focusable="false">
                <path d="M16.5 3.5a2.1 2.1 0 0 1 3 3l-10 10L6 17l.5-3.5 10-10z"></path>
              </svg>
            </button>
          </div>
          <p class="hw-meta">source: <%= @entity.source %></p>
          <p class="hw-meta">Area: <%= @area_name %></p>
        </div>
        <span :if={@target_type == :group} class="hw-status-badge">group</span>
        <span
          :if={@target_type == :light and to_string(@entity.source_id) != Util.display_name(@entity)}
          class="hw-status-badge"
          title="Source ID"
        >
          ID <%= @entity.source_id %>
        </span>
      </div>

      <div :if={!@available} class="hw-callout hw-callout-warning hw-callout-block">
        <strong>Group unavailable</strong>
        <p>Check the group and its members on the bridge, then reimport to restore controls.</p>
        <a class="hw-button" href={"/config/bridges/#{@entity.bridge_id}/reimport"}>Review bridge</a>
      </div>
      <div :if={@available} class="hw-entity-control-row">
        <button
          class={"hw-button #{if Map.get(@state, :power, :off) in [:on, "on", true], do: "hw-button-on", else: "hw-button-off"}"}
          phx-click="toggle"
          phx-value-type={@target_type}
          phx-value-id={@entity.id}
        >On/Off</button>
        <HueworksWeb.EntityControlComponents.controls
          target={@entity}
          target_type={@target_type}
          state_map={%{@entity.id => @state}}
          disabled={@locked}
        />
      </div>
    </article>
    """
  end
end
