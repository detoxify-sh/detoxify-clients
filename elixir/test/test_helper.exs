# The conformance cases need conformance/server.mjs running; without its address they
# are excluded (reported, not failed), so `mix test` alone still runs the unit tests.
exclude =
  if System.get_env("DETOXIFY_CONFORMANCE_URL") in [nil, ""], do: [:conformance], else: []

# The cache stores' tests against a real Redis, PostgreSQL and MariaDB or MySQL each need its
# address, and are excluded without it.
stores = [
  redis: "DETOXIFY_TEST_REDIS_URL",
  postgres: "DETOXIFY_TEST_POSTGRES_URL",
  mysql: "DETOXIFY_TEST_MYSQL_URL"
]

exclude =
  exclude ++ for {tag, variable} <- stores, System.get_env(variable) in [nil, ""], do: tag

ExUnit.start(exclude: exclude)
