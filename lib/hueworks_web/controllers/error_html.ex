defmodule HueworksWeb.ErrorHTML do
  def render("404.html", _assigns) do
    "Page not found"
  end

  def render("500.html", _assigns) do
    "Internal server error"
  end

  # Any other status an exception carries (400, 403, 406, 413, ...) keeps that status.
  def render(template, _assigns) do
    Phoenix.Controller.status_message_from_template(template)
  end
end
