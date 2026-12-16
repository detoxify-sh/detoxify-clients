defmodule DetoxifySh.MixProject do
  use Mix.Project

  # The one place the version is written here, equal to the repository's VERSION. The client
  # reads it back at compile time for its User-Agent.
  @version "1.1.0"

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
      # :inets for :httpd_util, which reads a Retry-After given as an HTTP date.
      extra_applications: [:logger, :inets]
    ]
  end

  defp deps do
    [
      {:req, "~> 0.5"},
      # Req's own JSON library, named here because the client calls it directly.
      {:jason, "~> 1.4"},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false}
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
