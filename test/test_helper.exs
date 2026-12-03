Code.require_file("support/logger_filters.exs", __DIR__)

_ =
  :logger.add_primary_filter(
    :hueworks_suppress_exqlite_client_exits,
    {&Hueworks.TestLogFilter.suppress_exqlite_client_exits/2, nil}
  )

# Bug-hunt tests reproduce open findings in planning/bug-hunt/01-findings.md and are
# expected to fail until fixed. Run them with `mix test --only bug_hunt`.
ExUnit.start(exclude: [:bug_hunt])
Ecto.Adapters.SQL.Sandbox.mode(Hueworks.Repo, :manual)
