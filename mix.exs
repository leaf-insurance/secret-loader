defmodule SecretLoader.MixProject do
  use Mix.Project

  def project do
    [
      app: :secret_loader,
      version: "0.1.0",
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      description:
        "Load runtime secrets from systemd credentials, files, environment variables, and setec.",
      package: package(),
      docs: [main: "readme", extras: ["README.md", "CHANGELOG.md"]],
      deps: deps()
    ]
  end

  def application, do: [extra_applications: [:inets, :ssl, :crypto]]

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:ex_doc, "~> 0.34", only: :dev, runtime: false}
    ]
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"Documentation" => "https://hexdocs.pm/secret_loader"},
      files: ["lib", "mix.exs", ".formatter.exs", "README.md", "LICENSE", "CHANGELOG.md"]
    ]
  end
end
