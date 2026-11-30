# SecretLoader

Load Elixir runtime secrets from systemd credentials, files, environment
variables, or setec, with no third-party runtime dependencies. Requires Elixir
1.18 or later (uses built-in `JSON` and OTP's HTTP/TLS clients).

## Installation

After publishing to Hex, add this dependency to `mix.exs`:

```elixir
{:secret_loader, "~> 0.1.0"}
```

Keep it as a normal runtime dependency so it is included in releases.

## Reading secrets

```elixir
SecretLoader.get_secret("API_TOKEN")
SecretLoader.get_secret("TLS_CERTIFICATE", as: :path)
```

For `API_TOKEN`, sources are checked in this order:

1. A regular file at `$CREDENTIALS_DIRECTORY/api_token`.
2. The file named by `$API_TOKEN_FILE`.
3. The value of `$API_TOKEN`.
4. setec, if `SETEC_SERVER` is set, at `<prefix>api_token`, where the prefix is
   `SETEC_PREFIX`, defaulting to `<config_env>/`.

The first available source wins. Missing secrets return `nil`; empty sources do
not fall back to another source. Values have leading and trailing whitespace
removed. A selected file that cannot be read raises `File.Error` rather than
silently falling back.

With `as: :path`, local file contents are never read and paths are not trimmed. A direct
environment value is treated as a path too. Only systemd credentials are checked
for being regular files; `NAME_FILE` and direct paths are not validated.

Secret names and file paths should come from trusted configuration, not user
input. Do not log returned values or dump application configuration containing
secrets. Use path mode when a downstream library can read a protected file itself.

## Runtime configuration

In `config/runtime.exs`:

```elixir
import Config

[
  {"DATABASE_PASSWORD", :my_app, [MyApp.Repo, :password], required_in: [:prod]},
  {"API_TOKEN", :my_app, [MyApp.Client, :auth, :token]},
  {"TLS_CERTIFICATE", :my_app, [:tls, :certfile],
   as: :path, load_in: [:prod], required_in: [:prod]}
]
|> SecretLoader.prefetch()
|> Enum.each(&SecretLoader.load/1)
```

Each tuple contains the secret name, application, non-empty list of nested keys,
and optional keyword options. Configuration is deep-merged with `Config.config/2`,
so sibling settings are preserved. Missing optional secrets leave defaults alone.

| Option | Default | Meaning |
| --- | --- | --- |
| `:as` | `:value` | Read a trimmed value, or return a verbatim `:path`. |
| `:load_in` | `[:dev, :prod, :demo]` | Config environments in which to load. |
| `:required_in` | `[]` | Environments in which a missing or empty secret raises. |

`:required_in` only applies in environments included in `:load_in`. Include
`:test` or custom environments explicitly when needed. The default preserves the
original loader's behavior, including its `:demo` environment.

`load/1` must run during Config evaluation. Use `runtime.exs`, not compile-time
`config.exs`, since dependencies may not yet be compiled there. Environments come
from `Config.config_env/0`; Mix and a running SecretLoader application are not
needed in releases. Local lookups with `get_secret/2` can be called independently
of Config; setec lookups need Config evaluation unless `SETEC_PREFIX` is set.

## systemd example

```ini
[Service]
LoadCredential=api_token:/etc/my_app/api_token
```

systemd sets `CREDENTIALS_DIRECTORY`; `SecretLoader.get_secret("API_TOKEN")` reads
the lowercase `api_token` credential. See the
[systemd credentials documentation](https://systemd.io/CREDENTIALS/).

## setec

Set `SETEC_SERVER` to your [setec](https://github.com/tailscale/setec) server URL.
The loader POSTs to `/api/get` with `Name: "<prefix><lowercased name>"` and
`Version: 0`, includes the `Sec-X-Tailscale-No-Browsers: setec` header, and decodes
the base64 `Value`. Authentication is via tailnet identity, not a token. Local
sources always override setec, including empty local values. HTTPS verifies the
server certificate and hostname, and redirects are not followed.

`prefetch/1` returns its input unchanged and fetches eligible, non-local names
once each, with at most eight concurrent requests. Results (including `nil`) are
cached in the calling process by server and prefix. Call `load/1` in that
same process. Another prefetch refreshes eligible entries. Without `SETEC_SERVER`,
prefetching is a no-op. Standalone, non-prefetched lookups are not cached.

Requests have a 2-second connection timeout and a 5-second request timeout.
Missing, denied, unreachable, or invalid responses yield `nil`, leaving
`:required_in` to enforce availability. Failures other than 404 emit a warning,
without response bodies or secret values.

For `as: :path`, remote values are written **without trimming** to mode-0600 files
inside unique mode-0700 directories under `RUNTIME_DIRECTORY`, falling back to
the system temporary directory. Paths deliberately differ from the inline
loader's predictable `setec-<name>` filenames to avoid collisions and symlink
attacks. Keep these files for as long as consumers need them. The caller is
responsible for removing them and their containing directories; a systemd
`RuntimeDirectory` can manage their lifetime. Set `RUNTIME_DIRECTORY` to an
existing private directory when running outside systemd.

## Migrating from the inline loader

1. Add the dependency and run `mix deps.get`. Before publication, use
   `{:secret_loader, path: "../secret_loader"}` for local testing.
2. Remove the inline `defmodule SecretLoader ... end` from `config/runtime.exs`.
3. Keep existing `SecretLoader.get_secret/2`, `SecretLoader.load/1`, and
   `SecretLoader.prefetch/1` calls. When migrating from the older loader, add
   `|> SecretLoader.prefetch()` before `Enum.each/2` if using setec.

Source precedence, trimming, path mode, environment defaults, required-secret
checks, and deep merging are unchanged. No files in the original application
are changed by this extraction.

## Development and publishing

```sh
mix deps.get
mix format --check-formatted
mix test
mix docs
mix hex.build
```

Before publishing, confirm the package name is available, confirm the MIT license
and copyright attribution in `LICENSE`, and add your public repository URL to
`:links` in `mix.exs`. Review the generated package and documentation, then run
`mix hex.publish` with your Hex account. Nothing is published by `mix hex.build`.

## License

MIT — see [LICENSE](LICENSE).
