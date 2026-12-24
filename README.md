# HybridLoad

[![CI](https://github.com/himanshukale36/hybrid_load/actions/workflows/ci.yml/badge.svg)](https://github.com/himanshukale36/hybrid_load/actions/workflows/ci.yml) [![Gem Version](https://img.shields.io/gem/v/hybrid_load.svg)](https://rubygems.org/gems/hybrid_load)

HybridLoad is a build-time, manifest-backed loader for large Ruby and Rails applications.

It maps constants to their source files during deployment, installs Ruby autoloads without scanning directories at boot, preloads only selected boot-critical constants, and loads the rest on demand. Its Rails integration uses the hybrid boot strategy in production and development.

## Installation

For a Rails application, add HybridLoad with Bundler:

```bash
bundle add hybrid_load
```

This adds the gem to the `Gemfile` and installs the bundle, similar to adding an npm package with `npm install`. If you prefer to edit the `Gemfile` manually, add:

```ruby
gem "hybrid_load", "~> 0.2"
```

Then run:

```bash
bundle install
```

For non-Rails Ruby applications, install the gem directly:

```bash
gem install hybrid_load
```

## Releasing

Releases are published to RubyGems.org by GitHub Actions when a version tag is
pushed. Configure a RubyGems trusted publisher for this repository using
workflow `.github/workflows/release.yml` and the GitHub environment `release`,
then push a tag matching the gem version:

```bash
git tag v0.2.0
git push origin v0.2.0
```

The workflow uses RubyGems Trusted Publishing, so no long-lived API token is
stored in the repository.

## How hybrid boot works

HybridLoad has one Rails boot mode:

1. Read the prebuilt constant-to-file manifest.
2. Install autoload mappings for the application tree.
3. Preserve Rails' configured eager-loading policy.
4. Optionally preload constants listed in `HYBRID_LOAD_PRELOAD`.
5. Load every other file on first use.

Development reloads are supported. Rails reloads unload managed constants, rebuilds the manifest from the configured roots, and reinstalls the mappings.

HybridLoad wraps `Kernel#require` and `Kernel#require_relative` only to deliver managed-file load callbacks. Both hooks delegate to Ruby's original implementation; `require_relative` resolves `.rb` and native-extension candidates before delegating. Standard-library, RubyGems, and third-party require-hook behavior is covered by the compatibility tests.

## Eager loading versus lazy loading

`HybridLoad::Loader#setup` installs an autoload for every constant in the manifest; it does not load those files immediately. Therefore, everything is lazy-loaded by default and is loaded when the constant is first referenced.

Use `HYBRID_LOAD_PRELOAD` for the small set of constants that must be available during boot or before the first request:

```bash
HYBRID_LOAD_PRELOAD=User,Purchase,Link \
  RAILS_ENV=production bundle exec rails runner 'puts :ready'
```

The same choices are available through the loader API:

```ruby
loader.setup
loader.preload(%w[User Purchase Link]) # selective eager loading
loader.eager_load                       # load every manifest entry
loader.eager_load_dir("app/models")    # load one managed directory
loader.eager_load_namespace(Admin)      # load one namespace
```

Use `do_not_eager_load` to exclude a managed root from eager-loading operations. The exclusion does not disable its autoloads; excluded constants remain available through lazy loading.

## Rails application setup

### 1. Add the gem

If you have not already installed it, add HybridLoad to the application `Gemfile`:

```ruby
gem "hybrid_load", "~> 0.2"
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

For an application that already boots successfully with HybridLoad enabled, the
Rails-aware task reuses the active Rails autoloader's inflector and ignore
configuration. It also includes roots that Rails has ignored by default:

```bash
HYBRID_LOAD_MANIFEST=tmp/cache/rails/autoload_manifest.json \
  bundle exec rake hybrid_load:build
```

Manifest paths are stored relative to the manifest file, so a generated manifest can move with the application checkout. If development and production have different autoload roots, build separate manifests, for example:

```bash
HYBRID_LOAD_ROOTS="$(pwd)/app/models:$(pwd)/app/controllers:$(pwd)/app/services:$(pwd)/lib:$(pwd)/lib/mailer_previews" \
  bundle exec hybrid_load build tmp/cache/rails/autoload_manifest.development.json
```

Custom basename inflections can be supplied to the CLI as a comma-separated mapping:

```bash
HYBRID_LOAD_ROOTS="$(pwd)/app/models:$(pwd)/app/controllers:$(pwd)/app/services:$(pwd)/lib" \
HYBRID_LOAD_INFLECTIONS=html_parser=HTMLParser,api=API \
  bundle exec hybrid_load build tmp/cache/rails/autoload_manifest.json
```

For an existing Rails application, `bundle exec rake hybrid_load:build` derives roots and the configured inflector from the booted Rails autoloader.
Use the standalone CLI with explicit `HYBRID_LOAD_ROOTS` for the first manifest
build or to recover from a manifest that prevents Rails from booting.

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

These are isolated child-process loader timings, not whole Rails application timings. The benchmark runs equivalent policy pairs for Zeitwerk and HybridLoad:

- `full_eager`: load every manifest entry;
- `lazy`: setup followed by first use; and
- `selective_preload`: preload one boot-critical constant, then exercise the expected set.

By default, each case runs 30 alternating-order samples and reports median, p95, minimum, and maximum for total, manifest generation, setup, and load time, plus RSS, allocated objects, and GC counts. Set `HYBRID_LOAD_BENCH_RAW=1` to also emit every sample. The script does not claim PSS/USS or filesystem-cache independence. Treat the output as workload-specific measurements; it is not a production performance guarantee.

The regression matrix contains scenario tests and verifies constant resolution, ignored files, explicit namespaces, overlapping roots, hybrid preloading, eager compatibility, scoped constant lookup, and portable manifests. Rails integration tests boot a real fixture application across the supported Rails compatibility matrix in CI.

### Rails application measurements

The repository does not contain a production Rails fixture, database, or a reproducible system-call capture. Any application-specific boot numbers should therefore be published as externally supplied measurements with the Rails/Ruby/OS, manifest size, cache state, preload set, and exact commands recorded. Do not compare them with the synthetic benchmark above without matching policies and environments.

For a reproducible Puma smoke measurement, the fixture can be run with:

```bash
gem install rails -v '~> 8.1' puma --no-document
HYBRID_LOAD_MANIFEST=/path/to/manifest.json \
RAILS_APP_ROOT=test/fixtures/rails_app \
  ruby -Ilib benchmark/rails_puma.rb
```

The command reports boot time, first-request latency, and the Puma process RSS. Use `HYBRID_LOAD_MODE=zeitwerk` for the corresponding Zeitwerk run.

The benchmark intentionally uses direct RubyGems installation because this repository does not ship a `Gemfile`; Rails and Puma are benchmark-only dependencies and are not runtime gem dependencies.

## Fallback and limitations

HybridLoad supports production and development and replaces the Rails main autoloader with the manifest loader. It supports Rails development reloads through its own manifest reload path. Keep Zeitwerk for test unless you explicitly want to exercise HybridLoad in that environment.

Use Zeitwerk instead if the application:

- changes autoload roots dynamically without a reload cycle;
- depends on loader APIs that are not represented in the manifest.

To disable HybridLoad, remove or comment out the `HybridLoad.enable!` block in `config/boot.rb`. Rails will use Zeitwerk normally.
