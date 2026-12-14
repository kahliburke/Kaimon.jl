# A child Julia that loads the precompile caches this test process already uses: the same
# flags (`Pkg.test` adds `--check-bounds=yes`) and the same environment. A child started any
# other way precompiles KaimonGate and its dependencies again, and ZMQ's precompile workload
# intermittently crashes (#104).
child_julia() = `$(Base.julia_cmd()) --project=$(Base.active_project()) --startup-file=no`
