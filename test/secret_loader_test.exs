defmodule SecretLoaderTest do
  # Environment variables are VM-global.
  use ExUnit.Case, async: false

  import SecretLoader.Case

  @name "SECRET_LOADER_TEST_SECRET"
  @file_env "#{@name}_FILE"

  @moduletag :tmp_dir

  setup do: isolate_env(["CREDENTIALS_DIRECTORY", "SETEC_SERVER", @name, @file_env])

  describe "get_secret/2" do
    test "returns nil when no source exists" do
      assert SecretLoader.get_secret(@name) == nil
      assert SecretLoader.get_secret(@name, as: :path) == nil
    end

    test "trims direct environment values" do
      System.put_env(@name, " \tsecret\r\n")
      assert SecretLoader.get_secret(@name) == "secret"
    end

    test "reads and trims NAME_FILE before NAME", %{tmp_dir: directory} do
      path = Path.join(directory, "secret")
      File.write!(path, " file secret\n")
      System.put_env(@file_env, path)
      System.put_env(@name, "environment secret")
      assert SecretLoader.get_secret(@name) == "file secret"
    end

    test "prefers lowercase systemd credentials over both environment sources", %{
      tmp_dir: directory
    } do
      path = Path.join(directory, String.downcase(@name))
      File.write!(path, " credential secret\n")
      System.put_env("CREDENTIALS_DIRECTORY", directory)
      System.put_env(@file_env, Path.join(directory, "missing"))
      System.put_env(@name, "environment secret")
      assert SecretLoader.get_secret(@name) == "credential secret"
      assert SecretLoader.get_secret(@name, as: :path) == path
    end

    test "falls back when the credential is not a regular file", %{tmp_dir: directory} do
      System.put_env("CREDENTIALS_DIRECTORY", directory)
      System.put_env(@name, "fallback")
      assert SecretLoader.get_secret(@name) == "fallback"

      File.mkdir!(Path.join(directory, String.downcase(@name)))
      assert SecretLoader.get_secret(@name) == "fallback"
    end

    test "falls back to NAME_FILE when the credential is missing", %{tmp_dir: directory} do
      path = Path.join(directory, "other")
      File.write!(path, "file secret")
      System.put_env("CREDENTIALS_DIRECTORY", directory)
      System.put_env(@file_env, path)
      assert SecretLoader.get_secret(@name) == "file secret"
    end

    test "does not fall back from an empty credential", %{tmp_dir: directory} do
      File.write!(Path.join(directory, String.downcase(@name)), " \n")
      System.put_env("CREDENTIALS_DIRECTORY", directory)
      System.put_env(@name, "fallback")
      assert SecretLoader.get_secret(@name) == ""
    end

    test "does not fall back from an empty NAME_FILE", %{tmp_dir: directory} do
      path = Path.join(directory, "empty")
      File.write!(path, "")
      System.put_env(@file_env, path)
      System.put_env(@name, "fallback")
      assert SecretLoader.get_secret(@name) == ""
    end

    test "raises for unreadable NAME_FILE instead of falling back", %{tmp_dir: directory} do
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
      assert load(:prod, {@name, :example, [:token]}) == [example: [token: "secret"]]
    end

    test "deep-merges nested configuration without replacing siblings" do
      System.put_env(@name, "secret")

      config =
        load(:prod, {@name, :example, [Example.Client, :auth, :token]}, """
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

        assert load(unquote(env), {@name, :example, [:token]}) ==
                 [example: [token: "secret"]]
      end
    end

    test "skips test and custom environments by default" do
      System.put_env(@name, "secret")
      assert load(:test, {@name, :example, [:token]}) == []
      assert load(:staging, {@name, :example, [:token]}) == []
    end

    test "supports explicit test and custom environments" do
      System.put_env(@name, "secret")
      spec = {@name, :example, [:token], load_in: [:test, :staging]}
      assert load(:test, spec) == [example: [token: "secret"]]
      assert load(:staging, spec) == [example: [token: "secret"]]
      assert load(:prod, spec) == []
    end

    test "skipped environments neither read files nor enforce required_in", %{tmp_dir: dir} do
      System.put_env(@file_env, Path.join(dir, "missing"))

      assert load(:prod, {@name, :example, [:token], load_in: [], required_in: [:prod]}) ==
               []
    end

    test "missing and empty optional values preserve existing configuration" do
      prefix = "import Config; config :example, token: \"existing\""
      spec = {@name, :example, [:token]}
      assert load(:prod, spec, prefix) == [example: [token: "existing"]]

      for value <- ["", " \n\t"] do
        System.put_env(@name, value)
        assert load(:prod, spec, prefix) == [example: [token: "existing"]]
      end
    end

    test "missing and empty required values raise with only the secret name" do
      spec = {@name, :example, [:token], required_in: [:prod]}

      assert_raise RuntimeError, "Secret missing: #{@name}", fn -> load(:prod, spec) end

      System.put_env(@name, " \n\t")
      assert_raise RuntimeError, "Secret missing: #{@name}", fn -> load(:prod, spec) end
      assert load(:dev, spec) == []
    end

    test "loads file paths without reading them" do
      System.put_env(@file_env, " /nonexistent/cert.pem\n")

      assert load(:prod, {@name, :example, [:certfile], as: :path, required_in: [:prod]}) ==
               [example: [certfile: " /nonexistent/cert.pem\n"]]
    end

    test "rejects unknown options and invalid modes" do
      assert_raise ArgumentError, fn ->
        load(:prod, {@name, :example, [:token], unknown: true})
      end

      assert_raise ArgumentError, fn ->
        load(:prod, {@name, :example, [:token], as: :invalid})
      end
    end
  end

  defp load(env, spec, prefix \\ "") do
    evaluate(env, prefix <> "\n:ok = SecretLoader.load(#{inspect(spec)})")
  end
end
