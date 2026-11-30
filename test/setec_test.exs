defmodule SecretLoader.SetecTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  import SecretLoader.Case

  @name "SECRET_LOADER_SETEC_TEST"
  @other "SECRET_LOADER_SETEC_OTHER"
  @secret {@name, :example, [:token]}

  setup do
    isolate_env([
      "CREDENTIALS_DIRECTORY",
      "SETEC_SERVER",
      "SETEC_PREFIX",
      "RUNTIME_DIRECTORY",
      @name,
      "#{@name}_FILE",
      @other,
      "#{@other}_FILE"
    ])
  end

  test "setec is disabled unless explicitly configured" do
    assert SecretLoader.prefetch([@secret]) == [@secret]
    assert SecretLoader.get_secret(@name) == nil
  end

  test "requests the environment-qualified lowercase name and decodes the value" do
    server(fn _ -> value_response(" remote secret\n") end)
    assert load(:prod) == [example: [token: "remote secret"]]

    assert_received {:request, %{"Name" => "prod/secret_loader_setec_test", "Version" => 0},
                     headers}

    assert headers["sec-x-tailscale-no-browsers"] == "setec"
    assert headers["content-type"] == "application/json"
  end

  test "SETEC_PREFIX replaces the environment as the name's prefix" do
    server(fn _ -> value_response("remote") end)
    System.put_env("SETEC_PREFIX", "app/")
    assert load(:prod) == [example: [token: "remote"]]
    assert_received {:request, %{"Name" => "app/secret_loader_setec_test"}, _}
  end

  @tag :tmp_dir
  test "local values, files, and credentials override setec, even when empty", %{tmp_dir: dir} do
    server(fn _ -> flunk("local secrets must not request setec") end)
    System.put_env(@name, "local")
    assert load(:prod, prefetch: true) == [example: [token: "local"]]
    System.put_env(@name, "")
    assert load(:prod, prefetch: true) == []

    path = Path.join(dir, "local")
    File.write!(path, "file")
    System.put_env("#{@name}_FILE", path)
    assert load(:prod, prefetch: true) == [example: [token: "file"]]

    System.put_env("CREDENTIALS_DIRECTORY", dir)
    File.write!(Path.join(dir, String.downcase(@name)), "credential")
    assert load(:prod, prefetch: true) == [example: [token: "credential"]]
    refute_received {:request, _, _}
  end

  test "prefetch deduplicates names, skips excluded environments, and caches results" do
    server(fn _ -> value_response("cached") end)

    specs = [
      @secret,
      {@name, :other_app, [:token]},
      {@other, :example, [:other], load_in: [:dev]}
    ]

    config =
      evaluate(:prod, """
      secrets = #{inspect(specs)}
      ^secrets = SecretLoader.prefetch(secrets)
      Enum.each(secrets, &SecretLoader.load/1)
      """)

    assert config[:example][:token] == "cached"
    assert config[:other_app][:token] == "cached"
    assert_received {:request, %{"Name" => "prod/secret_loader_setec_test"}, _}
    refute_received {:request, _, _}

    assert load(:prod) == [example: [token: "cached"]]
    refute_received {:request, _, _}
  end

  test "prefetch caches misses and required_in still rejects missing secrets" do
    server(fn _ -> {404, "not found"} end)
    assert load(:prod, prefetch: true) == []
    assert_received {:request, _, _}

    assert_raise RuntimeError, "Secret missing: #{@name}", fn ->
      evaluate(:prod, """
      SecretLoader.load({#{inspect(@name)}, :example, [:token], required_in: [:prod]})
      """)
    end

    refute_received {:request, _, _}
  end

  test "cache is isolated by environment and server, and prefetch refreshes entries" do
    server(fn %{"Name" => name} -> value_response(name) end)
    assert load(:prod, prefetch: true) == [example: [token: "prod/secret_loader_setec_test"]]
    assert_received {:request, _, _}

    assert load(:dev) == [example: [token: "dev/secret_loader_setec_test"]]
    assert_received {:request, _, _}

    assert load(:prod, prefetch: true) == [example: [token: "prod/secret_loader_setec_test"]]
    assert_received {:request, _, _}

    server(fn _ -> value_response("new server") end)
    assert load(:prod) == [example: [token: "new server"]]
    assert_received {:request, _, _}

    System.delete_env("SETEC_SERVER")
    assert load(:prod) == []
  end

  test "prefetch makes concurrent requests" do
    parent = self()

    server(fn _ ->
      send(parent, {:waiting, self()})
      receive do: (:respond -> value_response("secret"))
    end)

    task =
      Task.async(fn ->
        evaluate(:prod, """
        SecretLoader.prefetch([#{inspect(@secret)}, #{inspect({@other, :example, [:other]})}])
        :ok
        """)
      end)

    # Neither request can finish until both have reached the server.
    assert_receive {:waiting, first}, 5_000
    assert_receive {:waiting, second}, 5_000
    send(first, :respond)
    send(second, :respond)
    assert Task.await(task) == []
  end

  @tag :tmp_dir
  test "path mode materializes untrimmed values with private permissions", %{tmp_dir: dir} do
    server(fn _ -> value_response(" PEM contents\n") end)
    System.put_env("RUNTIME_DIRECTORY", dir)

    config =
      evaluate(:prod, """
      SecretLoader.load({#{inspect(@name)}, :example, [:path], as: :path})
      """)

    path = config[:example][:path]
    assert String.starts_with?(path, dir <> "/")
    assert File.read!(path) == " PEM contents\n"
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
    assert Bitwise.band(File.stat!(Path.dirname(path)).mode, 0o777) == 0o700
  end

  test "path mode falls back to the temporary directory" do
    server(fn _ -> value_response("secret") end)

    config =
      evaluate(:prod, """
      SecretLoader.load({#{inspect(@name)}, :example, [:path], as: :path})
      """)

    path = config[:example][:path]
    on_exit(fn -> File.rm_rf!(Path.dirname(path)) end)
    assert Path.dirname(Path.dirname(path)) == System.tmp_dir!()
    assert File.read!(path) == "secret"
  end

  test "denied responses warn without leaking response bodies" do
    server(fn _ -> {403, "sensitive response"} end)
    warning = capture_io(:stderr, fn -> assert load(:prod) == [] end)
    assert warning =~ "403"
    refute warning =~ "sensitive response"
  end

  test "malformed JSON, missing values, and invalid base64 are treated as unavailable" do
    for body <- ["sensitive invalid JSON", "{}", ~s({"Value":123}), ~s({"Value":"!"})] do
      server(fn _ -> {200, body} end)
      warning = capture_io(:stderr, fn -> assert load(:prod) == [] end)
      assert warning =~ "invalid response"
      refute warning =~ body
    end
  end

  test "unreachable servers yield missing secrets" do
    # Reserve an ephemeral port and close it, rather than assuming a fixed port is free.
    {socket, port} = listen()
    :gen_tcp.close(socket)
    System.put_env("SETEC_SERVER", "http://127.0.0.1:#{port}")
    warning = capture_io(:stderr, fn -> assert load(:prod) == [] end)
    assert warning =~ "setec unreachable"
  end

  defp load(env, opts \\ []) do
    prefetch =
      if opts[:prefetch], do: "SecretLoader.prefetch([#{inspect(@secret)}])", else: ""

    evaluate(env, prefetch <> "\nSecretLoader.load(#{inspect(@secret)})")
  end

  defp value_response(value), do: {200, JSON.encode!(%{"Value" => Base.encode64(value)})}

  # A real loopback HTTP server exercises OTP's client without external services
  # or runtime/test dependencies. Every acceptor and handler is supervised.
  defp server(respond) do
    parent = self()
    {listener, port} = listen()
    supervisor = start_supervised!({Task.Supervisor, []}, id: make_ref())
    on_exit(fn -> :gen_tcp.close(listener) end)

    Task.Supervisor.start_child(supervisor, fn ->
      accept(listener, supervisor, parent, respond)
    end)

    System.put_env("SETEC_SERVER", "http://127.0.0.1:#{port}/")
  end

  defp listen do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(socket)
    {socket, port}
  end

  defp accept(listener, supervisor, parent, respond) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        Task.Supervisor.start_child(supervisor, fn ->
          try do
            :ok = :inet.setopts(socket, packet: :http_bin)

            {:ok, {:http_request, :POST, {:abs_path, "/api/get"}, _}} =
              :gen_tcp.recv(socket, 0, 5_000)

            headers = read_headers(socket, %{})
            :ok = :inet.setopts(socket, packet: :raw)
            length = String.to_integer(headers["content-length"])
            {:ok, body} = :gen_tcp.recv(socket, length, 5_000)
            request = JSON.decode!(body)
            send(parent, {:request, request, headers})
            {status, response} = respond.(request)

            :gen_tcp.send(socket, [
              "HTTP/1.1 #{status} Response\r\n",
              "content-type: application/json\r\n",
              "content-length: #{byte_size(response)}\r\n",
              "connection: close\r\n\r\n",
              response
            ])
          after
            :gen_tcp.close(socket)
          end
        end)

        accept(listener, supervisor, parent, respond)

      {:error, :closed} ->
        :ok
    end
  end

  defp read_headers(socket, headers) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, :http_eoh} ->
        headers

      {:ok, {:http_header, _, key, _, value}} ->
        read_headers(socket, Map.put(headers, String.downcase(to_string(key)), value))
    end
  end
end
