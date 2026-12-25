defmodule HueworksWeb.ConfigComponents do
  @moduledoc "Shared page layout, navigation, and overview cards for Config."

  use Phoenix.Component

  attr(:areas, :list, required: true)

  def scene_assignments(assigns) do
    ~H"""
    <div :if={@areas != []} class="hw-callout hw-callout-warning hw-callout-block">
      <strong>Some lights still need scene assignments.</strong>
      <p>Review them now or return to Areas later.</p>
      <div class="hw-actions hw-actions-start">
        <a :for={area <- @areas} href={"/areas/#{area.id}/scene-coverage"} class="hw-button">
          Review <%= Hueworks.Util.display_name(area) %> scenes
        </a>
      </div>
    </div>
    """
  end

  attr(:active, :atom, required: true)
  attr(:title, :string, required: true)
  attr(:subtitle, :string, default: nil)
  attr(:breadcrumbs, :list, default: [])
  attr(:flash, :map, default: nil)
  slot(:actions)
  slot(:inner_block, required: true)

  def page(assigns) do
    ~H"""
    <div class="hw-config-page">
      <.section_nav active={@active} />

      <HueworksWeb.PageComponents.page
        class="hw-config-shell hw-config-content-frame"
        eyebrow="Configuration"
        title={@title}
        subtitle={@subtitle}
        flash={@flash}
      >
        <:preamble>
          <.breadcrumbs :if={@breadcrumbs != []} items={@breadcrumbs} />
        </:preamble>
        <:actions :if={@actions != []}>
          <%= render_slot(@actions) %>
        </:actions>
        <%= render_slot(@inner_block) %>
      </HueworksWeb.PageComponents.page>
    </div>
    """
  end

  attr(:active, :atom, required: true)

  def section_nav(assigns) do
    assigns =
      assign(assigns, :items, [
        {:overview, "Overview", "/config"},
        {:general, "General", "/config/general"},
        {:bridges, "Bridges", "/config/bridges"},
        {:light_states, "Light States", "/config/light-states"},
        {:meta_scenes, "Meta Scenes", "/config/meta-scenes"},
        {:warm_profiles, "Warm Profiles", "/config/warm-profiles"},
        {:integrations, "Integrations", "/config/integrations"}
      ])

    ~H"""
    <nav class="hw-config-nav" aria-label="Configuration sections">
      <div class="hw-config-nav-inner hw-content-frame hw-config-content-frame">
        <a
          :for={{key, label, path} <- @items}
          href={path}
          class={["hw-config-nav-link", @active == key && "hw-config-nav-link-active"]}
          aria-current={if @active == key, do: "page"}
        >
          <%= label %>
        </a>
      </div>
    </nav>
    """
  end

  attr(:items, :list, required: true)

  def breadcrumbs(assigns) do
    ~H"""
    <nav class="hw-breadcrumbs" aria-label="Breadcrumb">
      <ol>
        <li :for={{item, index} <- Enum.with_index(@items)}>
          <span :if={index > 0} class="hw-breadcrumb-separator" aria-hidden="true">/</span>
          <a :if={item[:to]} href={item.to}><%= item.label %></a>
          <span :if={!item[:to]} aria-current="page"><%= item.label %></span>
        </li>
      </ol>
    </nav>
    """
  end

  attr(:title, :string, required: true)
  attr(:description, :string, required: true)
  attr(:href, :string, required: true)
  attr(:status, :string, required: true)
  attr(:tone, :atom, default: :quiet)
  slot(:detail)

  def overview_card(assigns) do
    ~H"""
    <a class="hw-config-overview-card" href={@href}>
      <div class="hw-config-overview-card-header">
        <h2><%= @title %></h2>
        <span class={["hw-status-badge", "hw-status-badge-#{@tone}"]}><%= @status %></span>
      </div>
      <p><%= @description %></p>
      <div :if={@detail != []} class="hw-config-overview-detail"><%= render_slot(@detail) %></div>
      <span class="hw-config-overview-link">Open <span aria-hidden="true">→</span></span>
    </a>
    """
  end

  @doc """
  Lists devices the bridge reported that the import deliberately leaves out, with the
  reason for each (`Hueworks.Import.Normalize.skipped/1`). Renders nothing when empty.
  """
  attr(:entries, :list, required: true)

  def not_imported(assigns) do
    ~H"""
    <section
      :if={@entries != []}
      class="hw-panel hw-review-section"
      id="not-imported"
      aria-label="Not imported"
    >
      <header class="hw-review-section-header">
        <div>
          <p class="hw-eyebrow">Left out</p>
          <h2>Not imported</h2>
          <p>The bridge reported these devices, but HueWorks does not import them.</p>
        </div>
        <span class="hw-count"><%= length(@entries) %></span>
      </header>
      <div class="hw-review-rows">
        <article
          :for={entry <- @entries}
          class="hw-tile hw-review-row"
          id={"not-imported-#{entry.source_id}"}
        >
          <div class="hw-review-entity">
            <h4><%= entry.name %></h4>
            <p><%= entry.source_id %> · <%= entry.reason %></p>
          </div>
        </article>
      </div>
    </section>
    """
  end
end
