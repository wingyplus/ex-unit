# ExUnit Dagger Toolchain

A toolchain for testing Elixir applications with automatic OpenTelemetry tracing.
It is the Elixir counterpart of [dagger/pytest](https://github.com/dagger/pytest);
see [Reference: dagger/pytest](#reference-daggerpytest) for how the two line up.

This toolchain automatically injects the [`ex_unit_otel`](ex_unit_otel/) formatter,
so test runs show up in the Dagger TUI and Dagger Cloud. No configuration
required, and no change to your `mix.exs`.

**Usage:**

On a Mix project:

- install the `ex-unit` toolchain: `dagger install github.com/wingyplus/ex_unit_otel`
- run tests: `dagger check ex-unit:test-all`. For each Mix project, it:
  - creates a container from the pinned Elixir/Erlang Alpine image (`images/elixir`),
    with `git` and a C toolchain for dependencies and Hex/rebar3 caches
  - compiles `ex_unit_otel` with that image's Elixir and OTP, before your source is
    added so it stays cached
  - adds your source (without your host's `deps` and `_build`) and runs
    `mix deps.get` and `mix deps.compile` in the `test` environment
  - runs `mix test` with the `ExUnitOtel` formatter next to the usual CLI output
  - exports one span per test module and per test, plus failure reports and
    captured logs as OTel logs

```console
$ dagger check ex-unit:test-all
...
== TESTS ==
  ✔ SampleTest  2 passed
  ✔ 2 passed
```

## Usage modes

The toolchain serves three levels of control:

1. **Plain toolchain**: install it and run `dagger check`. Your project is taken
   from the workspace automatically. The settings you are most likely to change
   are `elixirVersion` and `sourcePath` (for a project in a subdirectory of the
   workspace):

   ```toml
   [modules.ex-unit.settings]
   sourcePath = "/apps/backend"
   elixirVersion = "1.19-otp-28"
   args = ["--warnings-as-errors"]
   ```

   `elixirVersion` is a prefix of an official
   [`elixir`](https://hub.docker.com/_/elixir) image tag (`-alpine` is appended).
   Leave it empty to use the pinned default (Elixir 1.20.5, OTP 29).
2. **Custom image (drop-in)**: set `container` to your own image (your Elixir,
   your system packages). It replaces the default base; the module still
   installs `ex_unit_otel`, fetches dependencies and runs the tests.
3. **Embedded / custom**: call the building blocks directly:
   - `test`: the full pipeline (base -> ex_unit_otel -> source -> deps -> `mix test`).
     Set `skipInstallDeps: true` to skip mounting the source and fetching
     dependencies when your image already has both.
   - `testMix(ctr)`: run-only. Given a container that already has the source and
     dependencies, install `ex_unit_otel` and run `mix test`.
   - `installExUnitOtel(ctr)`: install only `ex_unit_otel` into your container,
     then run the tests yourself with:

     ```sh
     mix do compile --no-prune-code-paths + test --formatter ExUnit.CLIFormatter --formatter ExUnitOtel
     ```

   - `exUnitOtel`: the bundled `ex_unit_otel` library as a `Directory`, for
     fully manual integration (it is not published to Hex yet).

## How the formatter is injected

`ex_unit_otel` and its OpenTelemetry dependencies are compiled inside the target
container (so their bytecode matches its Elixir and OTP) and copied to
`/opt/ex_unit_otel/lib`, which is added to `ERL_LIBS`. Since Elixir 1.15, Mix
removes applications the project does not depend on from the code path. That
would hide the formatter, so the project is compiled with
`--no-prune-code-paths` in the same `mix do` run as `test`. This needs Elixir
1.15 or later.

If your project already depends on `opentelemetry`, the project's versions are
used and the formatter adds its spans to them. If it does not, the formatter
starts the SDK itself.

## Discovery

`projects(ws)` finds `mix.exs` roots with `Workspace.findRoots`. Results are
cwd-relative: the cwd and its descendants, plus at most one nearest enclosing
project. The walk skips `deps`, `_build` and `node_modules`.

`testAll` (the `test-all` check) tests the caller's project and its descendants,
never a strict ancestor (a `..` path). The apps of an umbrella project (one whose
`mix.exs` sets `apps_path`) are tested through the umbrella, not one by one:
an umbrella app on its own cannot resolve its shared `deps` and `_build`.
`testablePaths(ws)` shows what `testAll` will run.

## Development

```console
dagger check              # discovery-check, umbrella-check, cwd-scope-check, test-all
dagger -m ./tests/byo_container check     # installExUnitOtel / testMix on elixir:1.18-otp-27
cd tests/toolchain_sample && dagger call ex-unit test   # toolchain settings, elixirVersion
```

The module targets engine `v1.0.0-beta.31` (`Workspace.findRoots` and
`Directory.asWorkspace` need the 1.0 schema). With an older CLI, run
`dagger --x-release 1.0.0-beta.31 ...`. Workspace config is found from the git
root, so run these commands from a git checkout.

- `tests/discovery/ancestor` is a runnable repro tree. `cwd-scope-check` runs
  from its configless `work` directory, makes the ancestor's tests fail and
  proves they are skipped, then makes `work/app` fail and proves it is tested.
- `tests/discovery/umbrella` is an umbrella with two apps, for `umbrella-check`.
- `tests/byo_container` is a module that depends on this one and uses the
  lower-level functions on a custom, older Elixir image.
- `tests/toolchain_sample` uses this module as a toolchain with workspace
  settings, and has a Hex dependency.
- `ex_unit_otel/` is the formatter library itself (`cd ex_unit_otel && mix test`).
  `test-all` from the repository root also runs its suite in the toolchain.
  Those tests replace the global OpenTelemetry exporter, so the formatter
  wrapping that suite exports little of it.

## Reference: dagger/pytest

This module follows [dagger/pytest](https://github.com/dagger/pytest)
(`main.dang`, engine `v1.0.0-beta.10`), and `ex_unit_otel` follows its
[`pytest_otel`](https://github.com/dagger/pytest/tree/main/pytest_otel) plugin.
Upstream now points to [dagger/python](https://github.com/dagger/python) for the
maintained pytest toolchain.

| dagger/pytest | ex-unit | Notes |
|---------------|---------|-------|
| `pytest_otel/` | `ex_unit_otel/` | The bundled tracing library |
| `images/uv`, `images/alpine` | `images/elixir` | Pinned base images |
| `pythonVersion` | `elixirVersion` | A Python version for `uv venv` vs. an `elixir` image tag prefix |
| `runner` (`UV` / `PIP`), `envTarget` | - | Mix is the only tool; no virtual environments |
| `container`, `skipInstallDeps`, `args`, `sourcePath` | same | |
| `test`, `testAll`, `projects` | same | `testAll` also tests umbrellas through their root |
| `testUv` / `testPip` | `testMix` | Run-only on a prepared container |
| `installPytestOtel(ctr, runner, envTarget)` | `installExUnitOtel(ctr)` | Compiled in the container, injected with `ERL_LIBS` |
| `pytestOtel` | `exUnitOtel` | The library as a `Directory` |
| `discoveryCheck`, `cwdScopeCheck` | same | Plus `umbrellaCheck` |
| `tests/byo_uv`, `tests/byo_pip` | `tests/byo_container` | Takes the workspace explicitly, which beta.31 requires |
| `tests/*` toolchain fixtures (`dagger.json` `toolchains`) | `tests/toolchain_sample` (`dagger.toml` settings) | Toolchains moved to workspaces in beta.31 |
| `try { ... } catch { err => ... }` | `{ ... } rescue { else => ... }` | Dang syntax change in beta.31 |
