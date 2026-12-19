defmodule DetoxifySh.MixProject do
  use Mix.Project

  # The one place the version is written here, equal to the repository's VERSION. The client
  # reads it back at compile time for its User-Agent.
  @version "2.1.0"

  def project do
    [
      app: :detoxify_sh,
      version: @version,
      elixir: "~> 1.17",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description: "Client for the Detoxify API: toxicity scores for any text, from one call.",
      package: package(),
      name: "DetoxifySh",
      homepage_url: "https://detoxify.sh",
      docs: [main: "readme", extras: ["README.md"], source_ref: "v#{@version}"]
    ]
  end

  def application do
    [
      mod: {DetoxifySh.Application, []},
      # :inets for :httpd_util, which reads a Retry-After given as an HTTP date. :crypto for
      # the hashes of cache keys and result ids, and for checking a webhook's signature.
      extra_applications: [:logger, :inets, :crypto]
    ]
  end

  defp deps do
    [
      {:req, "~> 0.5"},
      # Req's own JSON library, named here because the client calls it directly.
      {:jason, "~> 1.4"},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false},
      # Only the tests use these, against real stores. The cache stores call whichever of
      # them the application using this package has; none is a dependency of the package.
      {:redix, "~> 1.5", only: :test},
      {:postgrex, "~> 0.19", only: :test},
      {:myxql, "~> 0.7", only: :test},
      {:exqlite, "~> 0.27", only: :test},
      {:ecto_sql, "~> 3.12", only: :test}
    ]
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"Homepage" => "https://detoxify.sh", "Docs" => "https://detoxify.sh/docs/"},
      files: ~w(lib mix.exs README.md .formatter.exs)
    ]
  end
end
