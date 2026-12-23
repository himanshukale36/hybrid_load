# HybridLoad

[![CI](https://github.com/himanshukale36/hybrid_load/actions/workflows/ci.yml/badge.svg)](https://github.com/himanshukale36/hybrid_load/actions/workflows/ci.yml)

HybridLoad is a build-time, manifest-backed loader for large Ruby and Rails applications.

It maps constants to their source files during deployment, installs Ruby autoloads without scanning directories at boot, preloads only selected boot-critical constants, and loads the rest on demand. Its Rails integration uses the hybrid boot strategy in production and development.

## How hybrid boot works

HybridLoad has one Rails boot mode:

1. Read the prebuilt constant-to-file manifest.
2. Install autoload mappings for the application tree.
3. Disable full Rails eager loading.
4. Optionally preload constants listed in `HYBRID_LOAD_PRELOAD`.
5. Load every other file on first use.

Development reloads are supported. Rails reloads unload managed constants, rebuilds the manifest from the configured roots, and reinstalls the mappings.

## Rails application setup

### 1. Add the gem

Add HybridLoad to the application `Gemfile`:

```ruby
gem "hybrid_load", require: false
```

Then install the bundle:

```bash
bundle install
```

### 2. Build a manifest

Build the manifest after the application source and dependencies are available. Include every autoload root managed by HybridLoad:

```bash
HYBRID_LOAD_ROOTS="$(pwd)/app/models:$(pwd)/app/controllers:$(pwd)/app/services:$(pwd)/lib" \
  bundle exec hybrid_load build tmp/cache/rails/autoload_manifest.json
```

The manifest stores absolute paths. Build it in the same checkout directory used by the Rails process. If development and production have different autoload roots, build separate manifests, for example:

```bash
HYBRID_LOAD_ROOTS="$(pwd)/app/models:$(pwd)/app/controllers:$(pwd)/app/services:$(pwd)/lib:$(pwd)/lib/mailer_previews" \
  bundle exec hybrid_load build tmp/cache/rails/autoload_manifest.development.json
```

Rebuild the manifest when files or autoload roots are added, removed, renamed, or moved. Development reloads also rebuild the in-memory manifest from its configured roots.

### 3. Enable HybridLoad before Rails boots

In `config/boot.rb`, after Bundler and Bootsnap setup but before the application requires Rails:

```ruby
unless ENV.fetch("RAILS_ENV", "development") == "test"
  require "hybrid_load"

  HybridLoad.enable!(
    manifest: ENV.fetch(
      "HYBRID_LOAD_MANIFEST",
      File.expand_path("../tmp/cache/rails/autoload_manifest.json", __dir__)
    )
  )
end
```

This enables HybridLoad automatically in both production and development. The example keeps test on Zeitwerk; remove the `unless` guard only if HybridLoad test reload behavior is also desired.

### 4. Configure the preload set

`HYBRID_LOAD_PRELOAD` is optional and accepts a comma-separated list of manifest constants that must be available before the first request:

```bash
HYBRID_LOAD_PRELOAD=User,Purchase,Link \
  RAILS_ENV=production bundle exec rails runner 'puts :ready'
```

Development uses the same hybrid configuration:

```bash
HYBRID_LOAD_MANIFEST=tmp/cache/rails/autoload_manifest.development.json \
HYBRID_LOAD_PRELOAD=User,Purchase \
  RAILS_ENV=development bundle exec rails server
```

### 5. Verify the loader

```bash
RAILS_ENV=production bundle exec rails runner \
  'puts Rails.autoloaders.main.class'
```

Expected output:

```text
HybridLoad::Loader
```

To verify development reload support:

```bash
RAILS_ENV=development bundle exec rails runner \
  'Rails.application.reloader.reload!; puts :reloaded'
```

## Deployment example

```bash
bundle install

HYBRID_LOAD_ROOTS="$(pwd)/app/models:$(pwd)/app/controllers:$(pwd)/app/services:$(pwd)/lib" \
  bundle exec hybrid_load build tmp/cache/rails/autoload_manifest.json

HYBRID_LOAD_PRELOAD=User,Purchase,Link \
  RAILS_ENV=production bundle exec rails runner 'puts :ready'
```

## Benchmarking

Run the synthetic comparison matrix with:

```bash
bundle exec rake benchmark
```

The matrix covers flat roots, nested namespaces, explicit namespaces, ignored files, overlapping roots, full eager compatibility, and hybrid first-use loading. The executable regression matrix is in `test/scenario_matrix_test.rb` and covers every scenario in both modes.

### Synthetic scenario benchmark

These are isolated child-process loader timings, not whole Rails application timings:

| Scenario | Zeitwerk eager | HybridLoad eager compatibility | HybridLoad hybrid first-use |
| --- | ---: | ---: | ---: |
| 2,000 flat files | 0.106s | 0.084s | 0.029s |
| 1,000 nested files | 0.066s | 0.055s | 0.019s |
| Explicit namespace | 0.023s | 0.009s | 0.010s |
| 1,500 ignored files | 0.084s | 0.067s | 0.024s |
| Overlapping roots | 0.024s | 0.010s | 0.010s |

The regression matrix contains 10 scenario tests and verifies constant resolution, ignored files, explicit namespaces, overlapping roots, hybrid preloading, and eager compatibility.

### Reference Rails application pilot

This benchmark was run against a large Rails application using a local MySQL 8.4 database, 66 production autoload roots, and a 1,947-entry HybridLoad manifest. Each timing is a cold process boot.

| Loader mode | Cold boot time | Under 5s |
| --- | ---: | :---: |
| Rails/Zeitwerk | 7.74–7.77s | No |
| HybridLoad hybrid mode | 3.57–3.62s | Yes |

HybridLoad hybrid mode was approximately 55% faster than the normal application boot and passed full production initialization, real database queries, representative models, and nested application constants.

File-related system calls during the application boot were reduced as follows:

| Metric | Rails/Zeitwerk | HybridLoad hybrid | Change |
| --- | ---: | ---: | ---: |
| Total file-related calls | 269,794 | 235,975 | 12.5% fewer |
| `openat` | 96,635 | 88,869 | 8.0% fewer |
| `newfstatat` | 29,220 | 21,849 | 25.2% fewer |
| `readlink` | 142,559 | 124,441 | 12.7% fewer |

### Development pilot

The same Rails application was booted in development with 68 autoload roots. Development Zeitwerk is already lazy, so startup is comparable rather than dramatically faster:

| Loader mode | Cold boot time |
| --- | ---: |
| Rails/Zeitwerk development | 3.27s |
| HybridLoad development | 3.22–3.37s |

HybridLoad development also passed `Rails.application.reloader.reload!` and rebuilt the manifest successfully.

## Fallback and limitations

HybridLoad supports production and development and replaces the Rails main autoloader with the manifest loader. It supports Rails development reloads through its own manifest reload path. Keep Zeitwerk for test unless you explicitly want to exercise HybridLoad in that environment.

Use Zeitwerk instead if the application:

- changes autoload roots dynamically without a reload cycle;
- deploys the application under a different absolute path after generating the manifest; or
- requires unsupported custom loader callbacks.

To disable HybridLoad, remove or comment out the `HybridLoad.enable!` block in `config/boot.rb`. Rails will use Zeitwerk normally.
