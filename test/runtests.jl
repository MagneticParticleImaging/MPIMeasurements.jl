using TestItemRunner

# Hardware tests are tagged `:hardware` and need the devices; see README.md
@run_package_tests filter = ti -> !(:hardware in ti.tags)

# Subpackages (e.g. MPIMeasurementsTinkerforge) are tested in a separate CI job
# against this checkout, see .github/workflows/ci.yml.
