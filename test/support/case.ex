defmodule SecretLoader.Case do
  @moduledoc false
  # Helpers shared by the test modules. Environment variables are VM-global, so
  # test modules using `isolate_env/1` must run with `async: false`.

  import ExUnit.Callbacks, only: [on_exit: 1]

  @doc "Clears `variables` for the test and restores their original values afterwards."
  def isolate_env(variables) do
    original = Map.new(variables, &{&1, System.get_env(&1)})
    Enum.each(variables, &System.delete_env/1)

    on_exit(fn ->
      Enum.each(original, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)

    :ok
  end

  @doc """
  Evaluates `code` as a `config/runtime.exs` file in `env`, returning the config.

  Evaluating real Config code also checks the library does not depend on
  `Mix.env/0`, which is `:test` throughout this suite.
  """
  def evaluate(env, code), do: Config.Reader.eval!("runtime.exs", code, env: env)
end
