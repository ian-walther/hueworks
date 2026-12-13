defmodule HueworksWeb.WarmProfileComponents do
  @moduledoc false
  use Phoenix.Component

  attr(:endpoint, :string, required: true)
  attr(:params, :map, required: true)

  def coordinates(assigns) do
    ~H"""
    <div class="hw-form-grid">
      <div :for={axis <- ~w(x y)} class="hw-field-group">
        <% field = @endpoint <> "_" <> axis %>
        <label class="hw-field-label" for={"warm_profile_" <> field}><%= axis %></label>
        <input id={"warm_profile_" <> field} name={"profile[#{field}]"} type="number"
          step="any" class="hw-field-input" value={@params[field]} />
      </div>
    </div>
    """
  end

  def usage_label(%{lights: lights, groups: groups}) do
    [count(length(lights), "light"), count(length(groups), "group")]
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> "Not assigned"
      parts -> "Used by " <> Enum.join(parts, " and ")
    end
  end

  def assignment_names(%{lights: lights, groups: groups}) do
    Enum.map_join(lights ++ groups, ", ", &(&1.display_name || &1.name))
  end

  defp count(0, _noun), do: nil
  defp count(1, noun), do: "1 #{noun}"
  defp count(n, noun), do: "#{n} #{noun}s"
end
