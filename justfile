# ASan and leak detection on/off (overridable with `just --set asan 0 --set leaks false test`).
asan := "1"
leaks := "1"
# Test build knobs (Nim 2.4), e.g. `just --set mm yrc test`, `just --set mode release test`.
#   mm:   orc | arc | yrc (thread-safe ORC, new in 2.4) | atomicArc
#   mode: debug (ASan + -d:useMalloc) | release (Nim's own allocator, no ASan:
#         the configuration users ship, and the only one that exercises
#         DuckDB-thread allocations through Nim's allocator)
#   ic:   off | on (--ic:on incremental compilation: a no-change rebuild of the
#         suite takes ~10s instead of ~70s). Off by default: with --ic:on on Nim
#         2.4.5 the process exit status ignores `programResult` (even a bare
#         `programResult = 1` exits 0), so failing unittest2 tests exit 0. Only
#         use it for fast local iteration, never to decide pass/fail.
mm := "orc"
mode := "debug"
ic := "off"
bench_root := "benchmarks"
bench_out := "nimcache/benchmarks"
profile_out := "profiles"

# Run all tests. Sequential by default, parallel with `just test 8`.
# Pass --features=arrow to also run narrow/Arrow tests.
# Pass --durations=N to print the N slowest tests (compile+run), slowest first.
# --durations=all prints every test. Example: `just test --durations=10`.
[arg('features', long='features', help='Pass arrow to also run narrow/Arrow tests')]
[arg('durations', long='durations', help='Print the N slowest tests (slowest first), or all')]
test cores="1" features="" durations="":
    #!/usr/bin/env bash
    set -euo pipefail

    if [[ ! "{{cores}}" =~ ^[0-9]+$ ]]; then
        echo "error: cores must be a positive integer, got '{{cores}}'" >&2
        echo "hint: just test 8 --features=arrow --durations=10" >&2
        exit 2
    fi

    DUR="{{durations}}"
    if [[ -n "$DUR" && "$DUR" != "all" && ! "$DUR" =~ ^[0-9]+$ ]]; then
        echo "error: --durations must be a non-negative integer or 'all', got '$DUR'" >&2
        exit 2
    fi

    # One output tree per mm/mode so configurations never share binaries or caches.
    OUT="nimcache/tests/{{mm}}-{{mode}}"; mkdir -p "$OUT"
    rm -f "$OUT"/*.duration "$OUT"/*.failed "$OUT/durations.sorted"
    FLAG=""
    if [[ "{{features}}" == "arrow" ]]; then
        FLAG="-d:features.nimdrake.arrow"
        FILES=(); while IFS= read -r f; do FILES+=("$f"); done < <(find tests -name 'test_*.nim' | sort)
    else
        FILES=(); while IFS= read -r f; do FILES+=("$f"); done < <(find tests -name 'test_*.nim' -not -path 'tests/narrow/*' | sort)
    fi

    ASAN="detect_leaks=1"; LSAN="suppressions=lsan.supp:print_suppressions=0"
    EXEEXT=""
    case "$(uname -s)" in
        MINGW*|MSYS*|CYGWIN*) EXEEXT=".exe";;
        Darwin) ASAN="detect_leaks=0"; LSAN="";;
    esac
    [[ "{{leaks}}" == "0" || "{{leaks}}" == "false" ]] && ASAN="detect_leaks=0" && LSAN=""

    run() {
        local f="$1" n; n="$(basename "$f" .nim)"; mkdir -p "$OUT/$n"
        local SAN="" BUILD
        if [[ "{{mode}}" == "release" ]]; then
            BUILD="-d:release --opt:speed"
        else
            BUILD="-d:debug -d:nimDebugDlOpen --opt:none --debuginfo:on --debugger:native"
            BUILD="$BUILD -d:useMalloc -d:noSignalHandler --passC:-O0 --passC:-g3"
            if [[ "{{asan}}" == "1" || "{{asan}}" == "true" ]]; then
                SAN="--passC:-fsanitize=address --passL:-fsanitize=address"
            fi
        fi
        local start end rc=0
        start=$(date +%s.%N)
        ASAN_OPTIONS="$ASAN" LSAN_OPTIONS="$LSAN" \
            nim c -r --verbosity:0 --hints:off --mm:{{mm}} --ic:{{ic}} \
            --excessiveStackTrace:on \
            $BUILD $FLAG $SAN \
            --nimcache:"$OUT/$n/cache" \
            -o:"$OUT/$n/$n$EXEEXT" "$f" || rc=$?
        end=$(date +%s.%N)
        awk -v s="$start" -v e="$end" -v n="$n" 'BEGIN{printf "%.3f\t%s\n", e-s, n}' > "$OUT/$n.duration"
        [[ $rc -eq 0 ]] || echo "FAILED: $f (exit $rc)" | tee "$OUT/$n.failed" >&2
        return $rc
    }
    export -f run
    export OUT ASAN LSAN EXEEXT FLAG

    # Run every file, then fail if any failed (compile error, failed check, crash).
    FAILED=0
    if [[ "{{cores}}" == "1" ]]; then
        for f in "${FILES[@]}"; do run "$f" || FAILED=1; done
    else
        printf '%s\n' "${FILES[@]}" | xargs -P "{{cores}}" -I {} bash -c 'run "$1"' _ {} || FAILED=1
    fi

    if [[ -n "$DUR" ]]; then
        echo
        echo "Slowest tests (compile + run, seconds):"
        {
            for f in "$OUT"/*.duration; do [[ -f "$f" ]] && cat "$f"; done
        } | sort -t$'\t' -k1,1 -rn -o "$OUT/durations.sorted"
        if [[ "$DUR" == "all" ]]; then
            cat "$OUT/durations.sorted"
        else
            head -n "$DUR" "$OUT/durations.sorted"
        fi
    fi
    exit $FAILED

# Run the scenario benchmarks (benchmarks/scenarios/sc_*.nim) in release mode,
# then rank every NimDrake case by its ratio to the floor it is paired with
# (raw C API, plain SQL or DuckDB built-in; see rank.py). Rounds interleave the
# files, so drift spreads over all cases; 3 rounds give a usable median.
# Examples: `just benchmark`, `just benchmark benchmarks/scenarios/sc_fetch.nim`,
# `just benchmark "" 3 benchmarks/results/baseline`.
benchmark target="" rounds="1" output="":
    #!/usr/bin/env bash
    set -euo pipefail
    dir="{{bench_root}}/scenarios"
    out="{{output}}"
    [[ -n "$out" ]] || out="{{bench_root}}/results/$(date +%Y%m%d_%H%M%S)"
    mkdir -p "$out" "{{bench_out}}"
    target="{{target}}"
    files=()
    if [[ -z "$target" ]]; then
        for file in "$dir"/sc_*.nim; do [[ -f "$file" ]] && files+=("$file"); done
    elif [[ -f "$target" ]]; then
        files=("$target")
    else
        printf 'benchmark target not found: %s\n' "$target" >&2
        exit 2
    fi
    [[ ${#files[@]} -gt 0 ]] || { printf 'no scenario files found\n' >&2; exit 2; }
    for file in "${files[@]}"; do
        name="$(basename "$file" .nim)"
        echo "==> build $file"
        nim c --verbosity:0 --hints:off -d:release --opt:speed --mm:orc \
            -o:"{{bench_out}}/$name" "$file"
    done
    for r in $(seq 1 "{{rounds}}"); do
        for file in "${files[@]}"; do
            name="$(basename "$file" .nim)"
            echo "==> round $r: $name"
            "{{bench_out}}/$name" --out "$out/$name.r$r.json"
        done
    done
    python3 "$dir/rank.py" "$out" | tee "$out/ranking.md"
    echo "Benchmark results: $out"

# Compare two `just benchmark` result directories case by case. With a
# threshold > 0 (percent), fail when a NimDrake case got slower by more than
# that with non-overlapping ranges. Runs made at different times drift by a
# few percent; use benchmark-ab for small effects.
benchmark-compare baseline candidate threshold="0":
    python3 "{{bench_root}}/scenarios/compare.py" "{{baseline}}" "{{candidate}}" "{{threshold}}"

# A/B the working tree's src/ against a git ref's (e.g. main) on chosen
# cases of one scenario file: same benchmark code, interleaved rounds.
# Example: `just benchmark-ab benchmarks/scenarios/sc_udf.nim main 5 agg_nim agg_builtin`.
benchmark-ab file base rounds +cases:
    benchmarks/scenarios/ab.sh "{{file}}" "{{base}}" "{{rounds}}" "{{bench_out}}/ab" {{cases}}

# CI benchmark gate, run locally the way the workflow does: compare `src/`
# from `base` with the working tree over the light suite (ci_suite.txt),
# building both trees with the same benchmark code and running them in
# interleaved rounds. Any FAIL candidate is re-run for 10 confirmation rounds;
# the table goes to stdout and <output>/summary.md. Report mode by default;
# set BENCH_MODE=gate to exit 1 on a confirmed regression (and BENCH_SUITE to
# use another suite file).
# Example: `just benchmark-ci main 7`, `BENCH_MODE=gate just benchmark-ci main 7`.
benchmark-ci base="main" rounds="7" output="nimcache/benchmarks/ci":
    #!/usr/bin/env bash
    set -euo pipefail
    dir=benchmarks/scenarios
    out="{{output}}"
    mode="${BENCH_MODE:-report}"
    suite="${BENCH_SUITE:-$dir/ci_suite.txt}"
    py=(python3 -B)
    "$dir/ci.sh" "{{base}}" "{{rounds}}" "$out" "$suite"
    rm -f "$out/confirm_suite.txt"
    "${py[@]}" "$dir/ci_compare.py" "$out/runs" --suite "$suite" \
        --summary "$out/summary.md" --confirm-out "$out/confirm_suite.txt" \
        --mode "$mode"
    candidates="$(grep -v '^[[:space:]]*#' "$out/confirm_suite.txt" |
        grep -v '^[[:space:]]*$' || true)"
    if [[ -n "$candidates" ]]; then
        n="$(printf '%s\n' "$candidates" | wc -l | tr -d ' ')"
        echo "==> $n FAIL candidate(s): confirmation run, 10 rounds"
        "$dir/ci.sh" "{{base}}" 10 "$out/confirm" "$out/confirm_suite.txt"
        "${py[@]}" "$dir/ci_compare.py" "$out/runs" --suite "$suite" \
            --summary "$out/summary.md" --mode "$mode" \
            --confirmed "$out/confirm/runs"
    fi

# Record one heaptrack profile of a scenario case run `iterations` times.
# Example: `just benchmark-heaptrack benchmarks/scenarios/sc_fetch.nim all_customer_nim 100`.
benchmark-heaptrack target case iterations="100":
    #!/usr/bin/env bash
    set -euo pipefail
    command -v heaptrack >/dev/null || { echo "heaptrack is required" >&2; exit 127; }
    command -v heaptrack_print >/dev/null || { echo "heaptrack_print is required" >&2; exit 127; }
    file="{{target}}"
    [[ -f "$file" ]] || { echo "benchmark file not found: $file" >&2; exit 2; }
    mkdir -p "{{bench_out}}" "{{profile_out}}"
    name="$(basename "$file" .nim)"
    binary="{{bench_out}}/$name-heaptrack"
    nim c --verbosity:0 --hints:off -d:release --opt:speed --mm:orc -d:useMalloc \
        --debuginfo:on --passC:-g --passC:-fno-omit-frame-pointer \
        --passL:-g -o:"$binary" "$file"
    base="{{profile_out}}/${name}-{{case}}-$(date +%Y%m%d_%H%M%S)"
    heaptrack --record-only -o "$base" "$binary" --case "{{case}}" -n "{{iterations}}"
    trace=""
    for candidate in "$base"*.zst "$base"*.gz; do [[ -f "$candidate" ]] && trace="$candidate"; done
    [[ -n "$trace" ]] || { echo "heaptrack trace not found for $base" >&2; exit 1; }
    heaptrack_print --print-allocators --print-peaks --print-temporary --print-leaks \
        -f "$trace" | tee "$trace.txt"
    echo "Heaptrack trace: $trace"

# narrow checkout mounted into the Docker tests (empty: narrow from Nimble).
narrow_dir := justfile_directory() / ".." / "narrow"

# DuckDB:Arrow GLib pairs for docker-matrix, covering both ends of the
# supported ranges (DuckDB 1.5-2.0, Arrow GLib 24-26).
docker_pairs := "1.5.6:24.0.0 2.0.1:26.0.1"

# Sources are mounted read-only; nothing is installed on the host. Pass an
# empty arrow ("") to skip the Arrow tests. Extra args go to `just test`.
#   just docker-test 1.5.6 24.0.0 8
# Run the suites in a clean Ubuntu container with pinned DuckDB and Arrow GLib.
docker-test duckdb="2.0.1" arrow="26.0.1" *args="":
    #!/usr/bin/env bash
    set -euo pipefail
    tag="nimdrake-test:duckdb-{{duckdb}}-arrow-{{ if arrow == "" { "none" } else { arrow } }}"
    docker build -q -t "$tag" --build-arg DUCKDB_VERSION={{duckdb}} --build-arg ARROW_VERSION={{arrow}} docker
    mounts=(-v "{{justfile_directory()}}:/src/NimDrake:ro")
    [[ -n "{{narrow_dir}}" && -f "{{narrow_dir}}/narrow.nimble" ]] && mounts+=(-v "{{narrow_dir}}:/src/narrow:ro")
    docker run --rm --cap-add=SYS_PTRACE "${mounts[@]}" "$tag" {{args}}

# docker-test for every pair in docker_pairs.
docker-matrix *args="":
    #!/usr/bin/env bash
    set -uo pipefail
    failed=()
    for pair in {{docker_pairs}}; do
        just docker-test "${pair%%:*}" "${pair#*:}" {{args}} || failed+=("$pair")
    done
    if (( ${#failed[@]} )); then echo "FAILED (duckdb:arrow): ${failed[*]}" >&2; exit 1; fi
    echo "all passed (duckdb:arrow): {{docker_pairs}}"

# Record a samply CPU profile of one scenario benchmark or unittest2 test run.
# `target` is a benchmark or test file; optional `pattern` is passed to the
# binary as a single argument (a unittest2 test-name glob).
# Example: `just samply benchmarks/scenarios/sc_fetch.nim`,
# `just samply tests/test_dsl_complex.nim "samply workload*"`.
samply target pattern="":
    #!/usr/bin/env bash
    set -euo pipefail
    samply_bin=""
    if command -v samply >/dev/null 2>&1; then
        samply_bin="$(command -v samply)"
    elif [[ -x "$HOME/.cargo/bin/samply" ]]; then
        samply_bin="$HOME/.cargo/bin/samply"
    else
        echo "samply is required" >&2
        echo "hint: install it with: cargo install samply" >&2
        exit 127
    fi
    file="{{target}}"
    [[ -f "$file" ]] || { echo "benchmark file not found: $file" >&2; exit 2; }
    mkdir -p "{{bench_out}}" "{{profile_out}}"
    name="$(basename "$file" .nim)"
    binary="{{bench_out}}/$name"
    nim c --verbosity:0 --hints:off -d:release -d:samply --opt:speed --mm:orc -d:useMalloc \
        --debuginfo:on --passC:-g --passC:-fno-omit-frame-pointer \
        --passL:-g -o:"$binary" "$file"
    output="{{profile_out}}/${name}-$(date +%Y%m%d_%H%M%S).json.gz"
    if [[ -n "{{pattern}}" ]]; then
        "$samply_bin" record -o "$output" -- "$binary" '{{pattern}}'
    else
        "$samply_bin" record -o "$output" -- "$binary"
    fi
    echo "Samply profile: $output"

# Regenerate FFI bindings from duckdb.h via Futhark.
generate:
    nim c -r -d:useFuthark -d:nodeclguards:true -d:exportall:true src/nimdrake.nim

# Vendor the matching DuckDB release asset into src/include/.
fetch-lib:
    nimble fetchLib

# Cross-build libduckdb for a target in tools/cross/targets.txt and vendor it
# into src/include/<target>/. Needs zig, cmake, ninja, git and llvm-strip.
# Example: `just build-duckdb 2.0.1 linux-armv7`.
build-duckdb version target extensions="core_functions;parquet;json;icu;tpch":
    tools/cross/build_duckdb.sh "{{version}}" "{{target}}" "{{extensions}}"

# Cross-compile the tests for a target and run them on a board over ssh,
# one at a time. Needs `just build-duckdb <version> <target>` first.
# Example: `just cross-test linux-armv7 user@192.168.0.100`, or with specific
# tests: `just cross-test linux-armv7 user@board tests/test_query.nim`.
# Knobs (environment): MODE=release|debug, MM, JOBS, REMOTE_DIR, TEST_TIMEOUT.
cross-test target host *tests:
    tools/cross/cross_test.sh "{{target}}" "{{host}}" {{tests}}

# Build the cookbook with nimibook; every snippet is executed and its output
# embedded in the book. Fails if any snippet breaks. Requires nimibook
# (`nimble install -y nimibook`) and libpcre on Linux (Ubuntu: libpcre3).
# When pcre is only available in the user's home (e.g. ~/.local/lib), it is
# picked up via LD_LIBRARY_PATH below. A missing directory is harmless.
cookbook:
    #!/usr/bin/env bash
    set -euo pipefail
    export LD_LIBRARY_PATH="${LD_LIBRARY_PATH:+$LD_LIBRARY_PATH:}$HOME/.local/lib"
    cd docs/cookbook
    nim r nbook.nim init
    nim r nbook.nim build --mm:arc

# Build the cookbook with the optional Arrow chapter's executable snippets.
# Requires narrow and the Arrow GLib development libraries.
cookbook-arrow:
    #!/usr/bin/env bash
    set -euo pipefail
    export LD_LIBRARY_PATH="${LD_LIBRARY_PATH:+$LD_LIBRARY_PATH:}$HOME/.local/lib"
    cd docs/cookbook
    nim r nbook.nim init
    nim r nbook.nim build --mm:arc -d:features.nimdrake.arrow

# Render the cookbook book (same as `cookbook`; kept for compatibility).
docs:
    just cookbook

# Enforce that every exported symbol has a doc comment (CI gate; see
# .github/workflows/docs.yml).
checkdocs:
    nim r --hints:off tools/checkdocs.nim

# `just release` checks origin/main and previews the notes, so local changes do
# not matter. `just release publish` also creates the tag and the GitHub release
# and installs the new version as a user would. See "Releasing" in README.md.
#
# Check that main can be released, or publish it with `just release publish`.
release action="check":
    #!/usr/bin/env bash
    set -euo pipefail
    fail() { echo "error: $*" >&2; exit 1; }
    [[ "{{action}}" == "check" || "{{action}}" == "publish" ]] ||
        fail "unknown action '{{action}}', use check or publish"

    git fetch -q --tags origin main
    commit="$(git rev-parse origin/main)"
    version="$(git show "$commit:nimdrake.nimble" | sed -n 's/^version *= *"\(.*\)"/\1/p')"
    [[ -n "$version" ]] || fail "no version in nimdrake.nimble"
    tag="v$version"
    [[ -z "$(git tag --list "$tag")" ]] ||
        fail "$tag already exists; raise the version in nimdrake.nimble"

    # A release needs its own changelog section, and nothing left unreleased.
    section() {
        git show "$commit:CHANGELOG.md" | awk -v heading="## [$1]" '
            /^## \[/ { found = index($0, heading) == 1; next } found'
    }
    [[ -n "$(section "$version" | tr -d '[:space:]')" ]] ||
        fail "CHANGELOG.md has no section for $version"
    [[ -z "$(section Unreleased | tr -d '[:space:]')" ]] ||
        fail "CHANGELOG.md still has entries under Unreleased"

    # Workflows skip commits that do not touch their files, so the newest run
    # on main is the one that covers this commit.
    for workflow in Tests Docs; do
        state="$(gh run list --branch main --workflow "$workflow" --limit 1 \
            --json status,conclusion --jq '.[0] | "\(.status) \(.conclusion)"')"
        [[ "$state" == "completed success" ]] ||
            fail "the last $workflow run on main is not green ($state)"
    done

    echo "Ready: $tag from ${commit:0:7}, Tests and Docs are green."
    if [[ "{{action}}" == "check" ]]; then
        echo; section "$version"
        echo "GitHub adds the merged pull requests. To publish: just release publish"
        exit 0
    fi

    section "$version" | gh release create "$tag" --target "$commit" \
        --title "$tag" --notes-file - --generate-notes

    mkdir -p nimcache
    dir="$(mktemp -d "$PWD/nimcache/release.XXXXXX")"
    trap 'rm -rf "$dir"' EXIT
    url="$(gh repo view --json url --jq .url)"
    (cd "$dir" && nimble --nimbleDir:"$dir" install -y "$url@$version") > "$dir/log" 2>&1 ||
        { tail -20 "$dir/log" >&2; fail "$tag is published, but installing it failed"; }
    compgen -G "$dir/pkgs2/nimdrake-$version-*" > /dev/null ||
        fail "$tag is published, but nimble installed another version"
    echo "Published $tag and installed it from $url."

# Remove all build artifacts.
clean:
    rm -rf nimcache coverage coverage.info

# Remove benchmark-only output without touching source or test artifacts.
benchmark-clean:
    rm -rf "{{bench_out}}" "{{profile_out}}" "{{bench_root}}/results"

# List all available commands.
default:
    @just --choose --justfile {{justfile()}}
