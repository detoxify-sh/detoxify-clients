# The conformance cases need conformance/server.mjs running; without its address they
# are excluded (reported, not failed), so `mix test` alone still runs the unit tests.
exclude =
  if System.get_env("DETOXIFY_CONFORMANCE_URL") in [nil, ""], do: [:conformance], else: []

ExUnit.start(exclude: exclude)
