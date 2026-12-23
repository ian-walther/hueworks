defmodule Hueworks.DocsContractBugHuntTest do
  @moduledoc """
  Failing reproductions for the X-DOC sweep: behavioral sentences in `README.md`,
  `SECURITY.md`, `docs/*.md`, and `planning/import-resync.md` checked against the code.
  Each test is named for the documented behavior and is excluded by default; run with
  `mix test <this file> --only bug_hunt`.
  """

  use ExUnit.Case, async: false

  @repo_root Path.expand("../..", __DIR__)

  describe "confirmed destructive operations (README.md Security boundary, SECURITY.md)" do
    test "the browser bundle acts on the data-confirm prompts the templates declare" do
      templates = templates_with("data-confirm")

      # Control: destructive buttons declare a prompt (bridge delete among them).
      assert "lib/hueworks_web/live/config/bridges_config_live.html.heex" in templates

      app_js = File.read!(Path.join(@repo_root, "assets/js/app.js"))

      # Control: the bundle is the Phoenix LiveView client, which has no confirm handling
      # of its own; `data-confirm` is implemented by phoenix_html's script.
      assert app_js =~ ~s(from "phoenix_live_view")

      assert app_js =~ "phoenix_html" or app_js =~ "data-confirm",
             "assets/js/app.js neither imports phoenix_html nor handles data-confirm, so the " <>
               "prompts declared in #{length(templates)} templates never appear"
    end

    test "every confirmation attribute in a template is one the browser bundle handles" do
      # Control: data-confirm is the attribute phoenix_html's script reads.
      phoenix_html_js =
        File.read!(Path.join(@repo_root, "deps/phoenix_html/priv/static/phoenix_html.js"))

      assert phoenix_html_js =~ "data-confirm"
      refute phoenix_html_js =~ "phx-confirm"

      live_view_js =
        File.read!(
          Path.join(@repo_root, "deps/phoenix_live_view/priv/static/phoenix_live_view.js")
        )

      app_js = File.read!(Path.join(@repo_root, "assets/js/app.js"))
      refute live_view_js =~ "phx-confirm"
      refute app_js =~ "phx-confirm"

      assert templates_with("phx-confirm") == []
    end
  end

  describe "HUEWORKS_RUNTIME_IO_DISABLED (README.md Development Notes)" do
    test "an I/O-disabled instance configures no mDNS host name to answer for" do
      keys = ["HUEWORKS_RUNTIME_IO_DISABLED", "HOMEKIT_MDNS_HOST"]
      previous = Map.new(keys, &{&1, System.get_env(&1)})

      on_exit(fn ->
        Enum.each(previous, fn
          {key, nil} -> System.delete_env(key)
          {key, value} -> System.put_env(key, value)
        end)
      end)

      runtime_exs = Path.join(@repo_root, "config/runtime.exs")
      System.delete_env("HOMEKIT_MDNS_HOST")

      # Control: a normal instance answers for the default HomeKit host name.
      System.delete_env("HUEWORKS_RUNTIME_IO_DISABLED")
      normal = Config.Reader.read!(runtime_exs, env: :dev)
      assert normal[:hueworks][:runtime_io_disabled] == false
      assert normal[:mdns_lite][:hosts] == ["hueworks"]

      System.put_env("HUEWORKS_RUNTIME_IO_DISABLED", "true")
      disabled = Config.Reader.read!(runtime_exs, env: :dev)

      # Control: the flag was read.
      assert disabled[:hueworks][:runtime_io_disabled] == true

      assert disabled[:mdns_lite][:skip_udp]
      refute disabled[:mdns_lite][:dns_bridge_enabled]
      System.put_env("HOMEKIT_MDNS_HOST", "my-house")
      overridden = Config.Reader.read!(runtime_exs, env: :dev)
      assert overridden[:mdns_lite][:hosts] == ["hueworks-offline"]
      assert overridden[:mdns_lite][:skip_udp]
    end
  end

  describe "bridge certificates stay out of what is distributed (SECURITY.md Secrets)" do
    test "the Docker build context excludes the default credentials directory" do
      dockerfile = File.read!(Path.join(@repo_root, "Dockerfile"))

      patterns =
        @repo_root
        |> Path.join(".dockerignore")
        |> File.read!()
        |> String.split("\n", trim: true)
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))
        |> Enum.map(&String.trim_leading(&1, "/"))
        |> Enum.map(&String.trim_trailing(&1, "/"))

      # Controls: uploaded Caseta certificates default to priv/credentials (README.md:173),
      # git already ignores that directory, and the image is built from all of priv/.
      assert File.read!(Path.join(@repo_root, "config/config.exs")) =~
               ~s|credentials_root: Path.expand("../priv/credentials", __DIR__)|

      assert File.read!(Path.join(@repo_root, ".gitignore")) =~ "/priv/credentials/"
      assert dockerfile =~ ~r/^COPY priv priv$/m

      # A .dockerignore pattern is anchored at the context root, so the existing
      # `credentials` entry covers ./credentials only.
      assert "credentials" in patterns

      assert Enum.any?(patterns, fn pattern ->
               pattern in [
                 "priv",
                 "priv/credentials",
                 "priv/credentials/**",
                 "priv/credentials/*"
               ] or
                 String.starts_with?(pattern, "**/credentials")
             end),
             "nothing in .dockerignore keeps priv/credentials out of `COPY priv priv`"
    end
  end

  # -- helpers ------------------------------------------------------------------

  defp templates_with(attribute) do
    @repo_root
    |> Path.join("lib/hueworks_web/**/*.{heex,ex}")
    |> Path.wildcard()
    |> Enum.filter(&(File.read!(&1) =~ attribute <> "="))
    |> Enum.map(&Path.relative_to(&1, @repo_root))
    |> Enum.sort()
  end
end
