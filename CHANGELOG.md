# Changelog

## 0.2.0 - 2026-12-24

- Scoped constant lookup across independent loaders while retaining the top-level fallback for compatibility.
- Added ownership-safe reloads, real load/unload callbacks, diagnostics, and concurrency regressions.
- Added validated, fingerprinted manifests with relative-path loading, path-boundary checks, atomic writes, and symlink-cycle protection.
- Added Rails main-autoloader integration coverage, CLI inflection configuration, and reproducible median/p95 benchmark policies.

## 0.1.0 - 2026-12-24

- Added build-time constant-to-file manifests.
- Added hybrid Rails boot for production and development.
- Added selective preloading with `HYBRID_LOAD_PRELOAD`.
- Added development manifest reload support.
- Added synthetic and real Rails application benchmarks.
