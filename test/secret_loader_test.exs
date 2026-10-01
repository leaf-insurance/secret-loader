defmodule SecretLoaderTest do
  # Environment variables are VM-global.
  use ExUnit.Case, async: false

  @name "SECRET_LOADER_TEST_SECRET"
  @file_env "#{@name}_FILE"

  setup do
    variables = ["CREDENTIALS_DIRECTORY", "SETEC_SERVER", @name, @file_env]
    original = Map.new(variables, &{&1, System.get_env(&1)})

    directory =
      Path.join(System.tmp_dir!(), "secret_loader_#{System.unique_integer([:positive])}")

    File.mkdir_p!(directory)

    on_exit(fn ->
      Enum.each(original, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)

      File.rm_rf!(directory)
    end)

    Enum.each(variables, &System.delete_env/1)
    {:ok, directory: directory}
  end

  describe "get_secret/2" do
    test "returns nil when no source exists" do
      assert SecretLoader.get_secret(@name) == nil
      assert SecretLoader.get_secret(@name, as: :path) == nil
    end

    test "trims direct environment values" do
      System.put_env(@name, " \tsecret\r\n")
      assert SecretLoader.get_secret(@name) == "secret"
    end

    test "reads and trims NAME_FILE before NAME", %{directory: directory} do
      path = Path.join(directory, "secret")
      File.write!(path, " file secret\n")
      System.put_env(@file_env, path)
      System.put_env(@name, "environment secret")
      assert SecretLoader.get_secret(@name) == "file secret"
    end

    test "prefers lowercase systemd credentials over both environment sources", %{
      directory: directory
    } do
      path = Path.join(directory, String.downcase(@name))
      File.write!(path, " credential secret\n")
      System.put_env("CREDENTIALS_DIRECTORY", directory)
      System.put_env(@file_env, Path.join(directory, "missing"))
      System.put_env(@name, "environment secret")
      assert SecretLoader.get_secret(@name) == "credential secret"
      assert SecretLoader.get_secret(@name, as: :path) == path
    end

    test "falls back when the credential is not a regular file", %{directory: directory} do
      System.put_env("CREDENTIALS_DIRECTORY", directory)
      System.put_env(@name, "fallback")
      assert SecretLoader.get_secret(@name) == "fallback"

      File.mkdir!(Path.join(directory, String.downcase(@name)))
      assert SecretLoader.get_secret(@name) == "fallback"
    end

    test "falls back to NAME_FILE when the credential is missing", %{directory: directory} do
      path = Path.join(directory, "other")
      File.write!(path, "file secret")
      System.put_env("CREDENTIALS_DIRECTORY", directory)
      System.put_env(@file_env, path)
      assert SecretLoader.get_secret(@name) == "file secret"
    end

    test "does not fall back from an empty credential", %{directory: directory} do
      File.write!(Path.join(directory, String.downcase(@name)), " \n")
      System.put_env("CREDENTIALS_DIRECTORY", directory)
      System.put_env(@name, "fallback")
      assert SecretLoader.get_secret(@name) == ""
    end

    test "does not fall back from an empty NAME_FILE", %{directory: directory} do
      path = Path.join(directory, "empty")
      File.write!(path, "")
      System.put_env(@file_env, path)
      System.put_env(@name, "fallback")
      assert SecretLoader.get_secret(@name) == ""
    end

    test "raises for unreadable NAME_FILE instead of falling back", %{directory: directory} do
      System.put_env(@file_env, Path.join(directory, "missing"))
      System.put_env(@name, "fallback")
      assert_raise File.Error, fn -> SecretLoader.get_secret(@name) end
    end

    test "returns NAME_FILE paths verbatim without reading or validating them" do
      System.put_env(@file_env, " /nonexistent/secret\n")
      System.put_env(@name, "fallback")
      assert SecretLoader.get_secret(@name, as: :path) == " /nonexistent/secret\n"
    end

    test "returns direct paths verbatim" do
      System.put_env(@name, " /nonexistent/secret\n")
      assert SecretLoader.get_secret(@name, as: :path) == " /nonexistent/secret\n"
    end

    test "rejects unknown options and invalid modes" do
      assert_raise ArgumentError, fn -> SecretLoader.get_secret(@name, trim: false) end

      assert_raise ArgumentError, "expected :as to be :value or :path", fn ->
        SecretLoader.get_secret(@name, as: :invalid)
      end
    end
  end

  describe "load/1" do
    test "supports the three-element tuple and top-level keys" do
      System.put_env(@name, "secret")
      assert evaluate(:prod, {@name, :example, [:token]}) == [example: [token: "secret"]]
    end

    test "deep-merges nested configuration without replacing siblings" do
      System.put_env(@name, "secret")

      config =
        evaluate(:prod, {@name, :example, [Example.Client, :auth, :token]}, """
        import Config
        config :example, Example.Client,
          auth: [token: "old", username: "user"], timeout: 1000
        config :example, :other, true
        """)

      assert config[:example][Example.Client][:auth] == [username: "user", token: "secret"]
      assert config[:example][Example.Client][:timeout] == 1000
      assert config[:example][:other] == true
    end

    for env <- [:dev, :prod, :demo] do
      test "loads by default in #{env}" do
        System.put_env(@name, "secret")

        assert evaluate(unquote(env), {@name, :example, [:token]}) ==
                 [example: [token: "secret"]]
      end
    end

    test "skips test and custom environments by default" do
      System.put_env(@name, "secret")
      assert evaluate(:test, {@name, :example, [:token]}) == []
      assert evaluate(:staging, {@name, :example, [:token]}) == []
    end

    test "supports explicit test and custom environments" do
      System.put_env(@name, "secret")
      spec = {@name, :example, [:token], load_in: [:test, :staging]}
      assert evaluate(:test, spec) == [example: [token: "secret"]]
      assert evaluate(:staging, spec) == [example: [token: "secret"]]
      assert evaluate(:prod, spec) == []
    end

    test "skipped environments neither read files nor enforce required_in", %{directory: dir} do
      System.put_env(@file_env, Path.join(dir, "missing"))

      assert evaluate(:prod, {@name, :example, [:token], load_in: [], required_in: [:prod]}) ==
               []
    end

    test "missing and empty optional values preserve existing configuration" do
      prefix = "import Config; config :example, token: \"existing\""
      spec = {@name, :example, [:token]}
      assert evaluate(:prod, spec, prefix) == [example: [token: "existing"]]

      for value <- ["", " \n\t"] do
        System.put_env(@name, value)
        assert evaluate(:prod, spec, prefix) == [example: [token: "existing"]]
      end
    end

    test "missing and empty required values raise with only the secret name" do
      spec = {@name, :example, [:token], required_in: [:prod]}

      assert_raise RuntimeError, "Secret missing: #{@name}", fn -> evaluate(:prod, spec) end

      System.put_env(@name, " \n\t")
      assert_raise RuntimeError, "Secret missing: #{@name}", fn -> evaluate(:prod, spec) end
      assert evaluate(:dev, spec) == []
    end

    test "loads file paths without reading them" do
      System.put_env(@file_env, " /nonexistent/cert.pem\n")

      assert evaluate(:prod, {@name, :example, [:certfile], as: :path, required_in: [:prod]}) ==
               [example: [certfile: " /nonexistent/cert.pem\n"]]
    end

    test "rejects unknown options and invalid modes" do
      assert_raise ArgumentError, fn ->
        evaluate(:prod, {@name, :example, [:token], unknown: true})
      end

      assert_raise ArgumentError, fn ->
        evaluate(:prod, {@name, :example, [:token], as: :invalid})
      end
    end
  end

  defp evaluate(env, spec, prefix \\ "") do
    # Evaluating real Config code also checks the library does not depend on
    # Mix.env(), which is :test throughout this suite.
    code = prefix <> "\n:ok = SecretLoader.load(#{inspect(spec)})"
    Config.Reader.eval!("runtime.exs", code, env: env)
  end
end
