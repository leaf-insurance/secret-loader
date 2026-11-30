defmodule SecretLoader do
  @moduledoc """
  Load runtime secrets from systemd credentials, files, environment variables, or setec.

  Sources are checked in this order:

    1. A regular file named `String.downcase(name)` in `CREDENTIALS_DIRECTORY`.
    2. The file named by the `NAME_FILE` environment variable.
    3. The `NAME` environment variable itself.
    4. setec, when `SETEC_SERVER` is set, using `<prefix><lowercased name>`. The
       prefix is `SETEC_PREFIX`, defaulting to `<config_env>/`.

  The first available source wins, even if its value is empty. File read errors
  are raised rather than falling back to a lower-priority source.

  Use `get_secret/2` anywhere, or `load/1` inside `config/runtime.exs` to write
  nested application configuration. setec access requires Config evaluation
  unless `SETEC_PREFIX` is set. There are no third-party runtime dependencies and
  Mix is not required in releases.

  See [systemd credentials](https://systemd.io/CREDENTIALS/) for details on
  `CREDENTIALS_DIRECTORY`.
  """

  import Config, only: [config_env: 0]

  @type mode :: :value | :path
  @type secret_option :: {:as, mode()}
  @type load_option ::
          secret_option() | {:required_in, [atom()]} | {:load_in, [atom()]}
  @type secret_spec ::
          {String.t(), atom(), [atom(), ...]}
          | {String.t(), atom(), [atom(), ...], [load_option()]}

  @doc """
  Reads a secret, returning `nil` when no source is available.

  Values are trimmed with `String.trim/1`, including values read directly from
  the environment. An empty or whitespace-only value returns `""`.

  With `as: :path`, returns the credential or `NAME_FILE` path without reading
  it. A direct `NAME` environment variable is then treated as a path too.
  Local paths are preserved verbatim. Only the systemd credential path is checked
  for being a regular file; other local paths are returned without validation.
  setec values requested as paths are written untrimmed to private files under
  `RUNTIME_DIRECTORY` (or the system temporary directory). The caller owns their
  cleanup; keep them available as long as consumers need them.

  Raises `File.Error` if a selected file cannot be read in value mode, or
  `ArgumentError` for unknown options or an unsupported `:as` value.
  """
  @spec get_secret(String.t(), [secret_option()]) :: String.t() | nil
  def get_secret(name, opts \\ []) when is_binary(name) do
    opts = Keyword.validate!(opts, as: :value)
    mode = Keyword.fetch!(opts, :as)

    unless mode in [:value, :path] do
      raise ArgumentError, "expected :as to be :value or :path"
    end

    resolve(local_source(name) || setec_source(name), mode)
  end

  @doc """
  Loads a secret into configuration during `Config` evaluation.

  Accepts `{name, app, keys}` or `{name, app, keys, opts}`. `keys` is a
  non-empty list of atoms describing a nested keyword-list path. Configuration
  is deep-merged using `Config.config/2`, preserving sibling keys.

  ## Options

    * `:as` - `:value` (default) or `:path`, as in `get_secret/2`.
    * `:load_in` - Config environments in which to load the secret.
      Defaults to `[:dev, :prod, :demo]` for compatibility with the original
      loader. Set this explicitly to include `:test` or custom environments.
    * `:required_in` - Config environments in which a missing or empty secret
      raises an error. Defaults to `[]`. Only applies when the environment is
      also included in `:load_in`.

  Missing optional secrets leave existing configuration untouched. Environments
  come from `Config.config_env/0`, not `Mix.env/0`, so releases are supported.
  This function must be called during configuration evaluation, normally in
  `config/runtime.exs` after dependencies have been compiled.

  ## Examples

      # In config/runtime.exs:
      SecretLoader.load({"DATABASE_PASSWORD", :my_app, [MyApp.Repo, :password],
        required_in: [:prod]})

      SecretLoader.load({"TLS_CERTIFICATE", :my_app, [:tls, :certfile],
        as: :path, load_in: [:prod], required_in: [:prod]})
  """
  @spec load(secret_spec()) :: :ok
  def load(secret) do
    {name, app, keys, opts} = normalize(secret)
    opts = options(opts)
    env = config_env()

    if env in opts[:load_in] do
      case get_secret(name, as: opts[:as]) do
        val when val in ["", nil] ->
          if env in opts[:required_in], do: raise("Secret missing: #{name}")

        value ->
          Config.config(app, List.foldr(keys, value, &[{&1, &2}]))
      end
    end

    :ok
  end

  @doc """
  Fetches eligible setec secrets concurrently and returns the original list.

  Pipe a list of `load/1` tuples through this function before loading it. Skips
  local sources and secrets excluded by `:load_in`, and fetches duplicate names
  only once. Up to eight requests run concurrently.

  Results, including missing secrets, are cached in the calling process, scoped
  to the server and prefix. Call `load/1` in the same process to use
  the cache. Calling `prefetch/1` again refreshes eligible entries. Without
  `SETEC_SERVER`, this is a no-op and does not require Config evaluation.
  """
  @spec prefetch([secret_spec()]) :: [secret_spec()]
  def prefetch(secrets) do
    if context = setec_context() do
      env = config_env()
      ensure_setec_client()

      for secret <- secrets,
          {name, _app, _keys, opts} = normalize(secret),
          env in options(opts)[:load_in],
          uniq: true do
        name
      end
      |> Enum.reject(&local_source/1)
      |> Task.async_stream(&{&1, setec_fetch(context, &1)},
        max_concurrency: 8,
        timeout: :infinity
      )
      |> Enum.each(fn {:ok, {name, value}} ->
        Process.put(cache_key(context, name), value)
      end)
    end

    secrets
  end

  defp normalize({name, app, keys}), do: {name, app, keys, []}
  defp normalize({_name, _app, _keys, _opts} = secret), do: secret

  defp options(opts) do
    Keyword.validate!(opts, as: :value, load_in: [:dev, :prod, :demo], required_in: [])
  end

  # Source discovery is mode-agnostic; `resolve/2` applies the mode once.
  defp local_source(name) do
    cond do
      path = path_from_credentials_dir(String.downcase(name)) -> {:file, path}
      path = System.get_env("#{name}_FILE") -> {:file, path}
      value = System.get_env(name) -> {:env, value}
      true -> nil
    end
  end

  defp setec_source(name) do
    if context = setec_context() do
      value =
        case Process.get(cache_key(context, name), :miss) do
          :miss ->
            ensure_setec_client()
            setec_fetch(context, name)

          value ->
            value
        end

      if value, do: {:remote, value}
    end
  end

  defp resolve(nil, _mode), do: nil

  # Newlines in authentication headers can cause HTTP clients to expose
  # secrets in error messages. Trim values, but never modify file paths.
  defp resolve(source, :value), do: source |> contents() |> String.trim()
  defp resolve({:remote, value}, :path), do: materialize(value)
  defp resolve({_source, path}, :path), do: path

  defp contents({:file, path}), do: File.read!(path)
  defp contents({_source, value}), do: value

  defp materialize(value) do
    root = System.get_env("RUNTIME_DIRECTORY") || System.tmp_dir!()
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    directory = Path.join(root, "secret-loader-#{suffix}")
    File.mkdir!(directory)
    File.chmod!(directory, 0o700)
    path = Path.join(directory, "secret")

    # Never follow a predictable filename or expose contents before chmod.
    File.open!(path, [:write, :binary, :exclusive], fn file ->
      File.chmod!(path, 0o600)
      :ok = IO.binwrite(file, value)
    end)

    path
  end

  defp setec_context do
    if server = System.get_env("SETEC_SERVER"),
      do: {server, System.get_env("SETEC_PREFIX") || "#{config_env()}/"}
  end

  defp setec_name({_server, prefix}, name), do: prefix <> String.downcase(name)

  defp cache_key({server, prefix}, name), do: {__MODULE__, server, prefix, name}

  defp setec_fetch({server, _env} = context, name) do
    secret = setec_name(context, name)

    request =
      {String.to_charlist(String.trim_trailing(server, "/") <> "/api/get"),
       [{~c"sec-x-tailscale-no-browsers", ~c"setec"}], ~c"application/json",
       JSON.encode!(%{"Name" => secret, "Version" => 0})}

    http_options = [
      connect_timeout: 2_000,
      timeout: 5_000,
      autoredirect: false,
      ssl: [
        verify: :verify_peer,
        cacerts: :public_key.cacerts_get(),
        customize_hostname_check: [
          match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
        ]
      ]
    ]

    case :httpc.request(:post, request, http_options, [body_format: :binary], __MODULE__) do
      {:ok, {{_, 200, _}, _headers, body}} ->
        with {:ok, %{"Value" => encoded}} when is_binary(encoded) <- JSON.decode(body),
             {:ok, value} <- Base.decode64(encoded) do
          value
        else
          _ ->
            IO.warn("setec returned an invalid response for #{secret}", [])
            nil
        end

      {:ok, {{_, 404, _}, _headers, _body}} ->
        nil

      {:ok, {{_, status, _}, _headers, _body}} ->
        # Response bodies can contain secrets; never include them in warnings.
        IO.warn("setec refused #{secret}: #{status}", [])
        nil

      {:error, _reason} ->
        IO.warn("setec unreachable for #{secret}", [])
        nil
    end
  end

  # Runtime configuration runs before the application's dependencies start.
  # Called once per prefetch batch or cache miss rather than per request.
  defp ensure_setec_client do
    {:ok, _} = Application.ensure_all_started([:inets, :ssl])

    case :inets.start(:httpc, profile: __MODULE__) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end

    :ok = :httpc.set_options([max_sessions: 8], __MODULE__)
  end

  defp path_from_credentials_dir(name) do
    if directory = System.get_env("CREDENTIALS_DIRECTORY") do
      path = Path.join(directory, name)
      if File.regular?(path), do: path
    end
  end
end
