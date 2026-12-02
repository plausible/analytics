import Config

config :plausible, PlausibleWeb.Endpoint,
  server: true,
  check_origin: false

config :plausible,
  paddle_classic_api: Plausible.Billing.PaddleClassic.DevApiMock,
  google_api: Plausible.Google.API.Mock,
  verification_checks_mod: Plausible.InstallationSupport.Verification.ChecksMock

config :phoenix, :stacktrace_depth, 20
config :phoenix, :plug_init_mode, :runtime

config :bcrypt_elixir, :log_rounds, 4

config :plausible, Plausible.Ingestion.Counters, enabled: false

config :plausible, Oban, testing: :manual

config :plausible, Plausible.Session.Salts, interval: :timer.hours(1)

config :plausible, PlausibleWeb.Api.RateLimit, burst_request_limit: 10_000

config :plausible, PlausibleWeb.MCP.Tools,
  test_tools: [PlausibleWeb.MCP.TestTools.SimpleText, PlausibleWeb.MCP.TestTools.ErrorHandling]
