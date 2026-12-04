# Tests

The tests run by `Pkg.test` need no hardware and no network. Devices are either simulated
or replaced by the test devices in `TestDevices.jl`; scanner configurations live in
`TestConfigs/`.

## Running the tests

The tests are [test items](https://www.julia-vscode.org/docs/stable/userguide/testitems/)
(`@testitem`), run by [TestItemRunner.jl](https://github.com/julia-vscode/TestItemRunner.jl).
Each test item runs in a module of its own; code shared between test items lives in
`@testmodule`s and `@testsnippet`s, which a test item requests with `setup = [...]`:

| Name               | Kind        | File                           | Content                                               |
|--------------------|-------------|--------------------------------|-------------------------------------------------------|
| `TestConfig`       | module      | `TestConfig.jl`                | `testConfigDir`, added to the configuration search path |
| `TestDevices`      | module      | `TestDevices.jl`               | device types used by the configurations in `TestConfigs/` |
| `TestStubs`        | module      | `TestStubs.jl`                 | stand-ins for protocols, control sequences and devices |
| `DeviceTests`      | module      | `Devices/DeviceTests.jl`       | `deviceTest` methods per device type; needs `TestConfig` before it in `setup` |
| `FlexibleDAQs`     | module      | `Scanner/ExtensibleScannerTest.jl` | a DAQ defined outside of MPIMeasurements          |
| `SequenceFixtures` | snippet     | `Sequences/SequenceFixtures.jl` | paths to the sequence files in `Sequences/TOML/`     |
| `SimulatedScanner` | snippet     | `Storage/SimulatedScanner.jl`  | `simulatedScanner`, `setDAQParams!` and `prepareRobot`; needs `TestConfig` before it in `setup` |
| `ProtocolEvents`   | snippet     | `Protocols/ProtocolEvents.jl`  | waiting for, answering and cancelling an executing protocol |

Device types are looked up by name, so types are defined in test modules, which are
evaluated once per process, and not in snippets, which are evaluated for every test item.

### All tests

From a checkout of the repository, run the tests in a temporary environment so that
nothing is added to your own environments:

```julia
using Pkg
Pkg.activate(temp = true)
Pkg.develop(path = "path/to/MPIMeasurements.jl")
Pkg.test("MPIMeasurements")
```

This runs all test items except the hardware tests. A full run takes a few minutes, most of
it for compilation.

The protocol tests execute protocols on the threads configured in the scanner, by default
threads 2 to 4, so Julia needs at least four threads, e.g. with the environment variable
`JULIA_NUM_THREADS=4`; `Pkg.test` passes the number of threads on to the tests.

### Single test items or tags

In VS Code with the Julia extension, the test items appear in the Testing view, where each
one can be run on its own; test items can also be filtered by tag there.

From the REPL, `TestItemRunner.run_tests` runs the test items selected by a filter function,
which receives the file name, the name and the tags of each test item. It needs an
environment with the test dependencies, e.g. one created with
[TestEnv.jl](https://github.com/JuliaTesting/TestEnv.jl):

```julia
using TestEnv                      # in an environment that has TestEnv
TestEnv.activate("MPIMeasurements")
using TestItemRunner
TestItemRunner.run_tests("path/to/MPIMeasurements.jl"; filter = ti -> ti.name == "Devices")
TestItemRunner.run_tests("path/to/MPIMeasurements.jl"; filter = ti -> endswith(ti.filename, "MDFTests.jl"))
```

### Hardware tests

Tests that need a device are tagged `:hardware` plus a tag for the device (`:igus`, `:isel`,
`:lakeshoref71`) and are excluded from `Pkg.test`. They ask for confirmation in dialogs and
need the Gtk package, which is not a test dependency. With the device connected, add Gtk to
the test environment and select the test item by its tag:

```julia
TestEnv.activate("MPIMeasurements")
Pkg.add("Gtk")
using TestItemRunner
TestItemRunner.run_tests("path/to/MPIMeasurements.jl"; filter = ti -> :igus in ti.tags)
```

## Measuring coverage

Pass `coverage = true` to write `*.cov` files next to the source files:

```julia
Pkg.test("MPIMeasurements"; coverage = true)
```

and summarize them with [CoverageTools.jl](https://github.com/JuliaCI/CoverageTools.jl),
e.g. in another temporary environment:

```julia
using Pkg
Pkg.activate(temp = true)
Pkg.add("CoverageTools")
using CoverageTools
coverage = process_folder("path/to/MPIMeasurements.jl/src")
covered, total = get_summary(coverage)
println("$covered of $total lines covered ($(round(100 * covered / total, digits = 1)) %)")
clean_folder("path/to/MPIMeasurements.jl") # removes the *.cov files again
```

The numbers differ slightly from those reported by Codecov in CI.

## Layout

| Directory    | Content                                                        |
|--------------|----------------------------------------------------------------|
| `Scanner/`   | Scanner construction from the configurations in `TestConfigs/` |
| `Devices/`   | Device tests with simulated devices                            |
| `Sequences/` | Sequence loading, accessors, channels; fixtures in `Sequences/TOML/` |
| `Storage/`   | Measurement buffers and MDF assembly                           |
| `Protocols/` | Protocols executed on simulated scanners                       |
| `Utils/`     | Configuration parsing, coordinates, channels, memory-mapped files |

Known bugs in the package are marked with `@test_broken` and a comment describing the
problem. When fixing one, turn the assertion into a normal `@test`.
