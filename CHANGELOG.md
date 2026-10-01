# Changelog

## 0.1.0

- Extract SecretLoader into a standalone library without third-party runtime dependencies.
- Incorporate setec fallback and concurrent prefetching from the flaky-tests branch.
- Scope prefetched values by server and environment; avoid logging remote response bodies.
- Materialize remote path secrets in unique private directories with mode-0600 files.
- Read secrets from systemd credentials, `NAME_FILE`, or `NAME`, in that order.
- Support returning file paths without reading secret contents.
- Load nested runtime configuration with environment-specific loading and requirements.
