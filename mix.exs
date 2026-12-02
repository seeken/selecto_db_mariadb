defmodule SelectoDBMariaDB.MixProject do
  use Mix.Project

  @selecto_ref "e9ed86463ce96aa94970988f725e0180a1abdda4"
  @version "0.5.0"
  @source_url "https://github.com/seeken/selecto_db_mariadb"

  def project do
    [
      app: :selecto_db_mariadb,
      version: @version,
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      name: "SelectoDBMariaDB",
      description: "MariaDB adapter package for Selecto",
      source_url: @source_url,
      package: package()
    ]
  end

  def application do
    [
      extra_applications: [:logger, :crypto]
    ]
  end

  defp deps do
    [
      selecto_dep(),
      {:myxql, "~> 0.8.2"},
      {:ex_doc, "~> 0.29", only: :dev, runtime: false}
    ]
  end

  defp selecto_dep do
    if System.get_env("SELECTO_HEX_PACKAGE_BUILD") == "1" do
      {:selecto, ">= 0.6.0 and < 0.7.0"}
    else
      ecosystem_dep(:selecto, "selecto", ref: @selecto_ref)
    end
  end

  defp package do
    [
      licenses: ["LicenseRef-O-Saasy"],
      links: %{
        "GitHub" => @source_url,
        "Selecto" => "https://github.com/seeken/selecto"
      }
    ]
  end

  # --- Selecto ecosystem dependency resolution -------------------------------
  # Resolves a sibling Selecto package from a local checkout when one is
  # available and from its pinned GitHub commit otherwise.
  #
  #   SELECTO_LIVE_<SIBLING>       path to a checkout, overriding discovery
  #   SELECTO_ECOSYSTEM_USE_LOCAL  1/true forces siblings, 0/false forces git
  #   SELECTO_ECOSYSTEM_GIT_URL    "ssh" fetches over SSH instead of HTTPS
  #
  # A mix.exs cannot depend on a package to compute its own deps, so this block
  # is duplicated verbatim across the Selecto repos. Keep the copies identical.
  defp ecosystem_dep(name, sibling_name, opts) do
    {ref, dep_opts} = Keyword.pop!(opts, :ref)

    case ecosystem_sibling_path(sibling_name) do
      nil -> {name, Keyword.merge(ecosystem_git_source(sibling_name, ref), dep_opts)}
      path -> {name, Keyword.put(dep_opts, :path, path)}
    end
  end

  defp ecosystem_git_source(sibling_name, ref) do
    case System.get_env("SELECTO_ECOSYSTEM_GIT_URL") do
      value when value in ["ssh", "SSH"] ->
        [git: "git@github.com:seeken/#{sibling_name}.git", ref: ref]

      _value ->
        [github: "seeken/#{sibling_name}", ref: ref]
    end
  end

  defp ecosystem_sibling_path(sibling_name) do
    case System.get_env("SELECTO_LIVE_" <> String.upcase(sibling_name)) do
      path when is_binary(path) and path != "" ->
        Path.expand(path, __DIR__)

      _value ->
        sibling = Path.expand("../#{sibling_name}", __DIR__)

        case System.get_env("SELECTO_ECOSYSTEM_USE_LOCAL") do
          value when value in ["0", "false", "FALSE", "no", "NO", "off", "OFF"] -> nil
          value when value in ["1", "true", "TRUE", "yes", "YES", "on", "ON"] -> sibling
          _value -> if File.dir?(sibling), do: sibling
        end
    end
  end
end
