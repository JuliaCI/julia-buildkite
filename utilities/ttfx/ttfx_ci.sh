#!/usr/bin/env bash
# TTFX benchmark job: measures the julia this build produced on the Julia-TTFX-Snippets
# tasks (precompile, load, run). On a pull request the master build of the merge-base is
# fetched too, the two are measured interleaved (ABBA) and compared, and robust
# regressions fail the job. On master and release branches the build is measured alone
# and the data kept as Buildkite artifacts. With TTFX_RELEASE set, a published release
# ("latest": the newest stable one; a series such as "1.10": its newest patch release;
# "1.14-nightly": the newest nightly of that release branch; "branch-nightly": that of the
# next release's branch) is measured alone instead of a build: the weekly reference runs. With TTFX_BASE=commit the build (the nightly
# optimized one) is compared with the regular build of the same commit instead. See README.md alongside this script.
set -euo pipefail

# shellcheck source=SCRIPTDIR/../build_envs.sh
source .buildkite/utilities/build_envs.sh

# The measured julia processes size their precompile tasks and image threads from
# JULIA_CPU_THREADS, which the scheduler sets to the host's width. Fix it at the width
# the series was recorded with (the M2s' performance cores), so a host that counts more
# cores runs the same measurement.
TTFX_THREADS="${TTFX_THREADS:-4}"
export JULIA_CPU_THREADS="${TTFX_THREADS}"

# The base build is always a regular one, also when the head is an optimized
# (macosopt) or from-source (macossrc) build
BASE_OS="${OS%opt}"
BASE_OS="${BASE_OS%src}"
if [[ "${BASE_OS}" != "macos" ]]; then
    echo "The TTFX job only knows how to re-sign and run macOS builds (got ${TRIPLET})" >&2
    exit 1
fi

TTFX_UTILS=".buildkite/utilities/ttfx"
TTFX_DIR="$(pwd)/ttfx"
TTFX_SNIPPETS_REPO="${TTFX_SNIPPETS_REPO:-https://github.com/tecosaur/Julia-TTFX-Snippets.git}"
TTFX_SNIPPETS_REF="${TTFX_SNIPPETS_REF:-main}"
TTFX_BLOCKS="${TTFX_BLOCKS:-2}"
TTFX_REPEATS="${TTFX_REPEATS:-3}"
# Runs of `julia -e ''` per arm and block, before the tasks; 0 skips them
TTFX_STARTUP_RUNS="${TTFX_STARTUP_RUNS:-30}"
# Also load each task with every stdlib loaded first; "off" skips that run
TTFX_STDLIBS="${TTFX_STDLIBS:-on}"
# Also record the retired instructions and CPU cycles of each task's precompile, load and
# run, the last two from one more untimed run of the task; "off" skips that
TTFX_COUNTERS="${TTFX_COUNTERS:-on}"
# "on" precompiles each task once per arm, in the first block (ttfx_bench.jl
# --precompile-once). Pull requests do, to halve the job's precompile time, unless they
# have the `needs TTFX check` label; master and release builds precompile in every
# block, since their series needs the lower noise.
if [[ ",${BUILDKITE_PULL_REQUEST_LABELS:-}," == *",needs TTFX check,"* ]]; then
    TTFX_PRECOMPILE_ONCE="${TTFX_PRECOMPILE_ONCE:-off}"
elif [[ "${BUILDKITE_PIPELINE_SLUG:-}" == "julia-pr" || "${BUILDKITE_PIPELINE_SLUG:-}" == julia-buildkite* ]]; then
    TTFX_PRECOMPILE_ONCE="${TTFX_PRECOMPILE_ONCE:-on}"
else
    TTFX_PRECOMPILE_ONCE="${TTFX_PRECOMPILE_ONCE:-off}"
fi
# Tasks not to run; "none" runs every task in the snippets checkout
TTFX_EXCLUDE="${TTFX_EXCLUDE:-${TTFX_UTILS}/exclude.txt}"
# The base build comes from where julia-ci stages its tarballs, or from the promoted
# nightlies once the staged object has expired. A pull request stacked on another one has
# its base on that pull request's branch, built by julia-pr and staged in its own bucket.
TTFX_BASE_STAGING_BUCKET="${TTFX_BASE_STAGING_BUCKET:-julialang-ephemeral-ci}"
TTFX_BASE_PR_STAGING_BUCKET="${TTFX_BASE_PR_STAGING_BUCKET:-julialang-ephemeral-pr}"
TTFX_NIGHTLIES_URL="${TTFX_NIGHTLIES_URL:-https://julialangnightlies-s3.julialang.org}"
# How long to wait for the merge-base's build; a macOS aarch64 build takes about 18 minutes
TTFX_BASE_WAIT_MINUTES="${TTFX_BASE_WAIT_MINUTES:-20}"
# Where the published releases are, and what names the newest stable one
TTFX_RELEASE="${TTFX_RELEASE:-}"
TTFX_RELEASES_URL="${TTFX_RELEASES_URL:-https://julialang-s3.julialang.org/bin}"
TTFX_LATEST_RELEASE_API="${TTFX_LATEST_RELEASE_API:-https://api.github.com/repos/JuliaLang/julia/releases/latest}"
TTFX_VERSIONS_URL="${TTFX_VERSIONS_URL:-${TTFX_RELEASES_URL}/versions.json}"
# "commit": compare with the regular build of this build's own commit rather than with
# the merge-base (the nightly optimized build, pipelines/main/misc/ttfx/ttfx_opt.yml).
# "src": compare with the merge-base built from source (a pull request's from-source
# build, pipelines/main/misc/ttfx/ttfx_src.yml).
TTFX_BASE="${TTFX_BASE:-}"

rm -rf "${TTFX_DIR}"
mkdir -p "${TTFX_DIR}"

# Whatever was measured is kept, even when the job fails part way
# shellcheck disable=SC2317,SC2329  # invoked by the EXIT trap
upload_results() {
    echo "--- Upload results"
    # The per-task trace-compile logs go as one tarball
    if compgen -G "ttfx/trace/*.log" >/dev/null; then
        tar -czf ttfx/trace-compile.tar.gz -C ttfx trace
    fi
    # The resolved manifests show which package versions each task measured
    if [[ -d ttfx/work ]]; then
        (cd ttfx/work && find . -path './tasks*' -name 'Manifest*.toml' | sed 's|^\./||' | sort |
            tar -czf ../manifests.tar.gz -T -) || rm -f ttfx/manifests.tar.gz
    fi
    local pattern
    for pattern in "ttfx/*.json" "ttfx/*.md" "ttfx/*.log" "ttfx/trace-compile.tar.gz" "ttfx/manifests.tar.gz" "ttfx/logs/*.log"; do
        if compgen -G "${pattern}" >/dev/null; then
            buildkite-agent artifact upload "${pattern}" || true
        fi
    done
}
trap upload_results EXIT

# Keep both arms in one directory, so their paths sort the same way against the shared
# depot. Next to it, only `head` sorted after `depot`, and each head process compiled
# an extra method for the `unique!` of a JLL's library paths.
ARMS_DIR="${TTFX_DIR}/arms"

# Extract a tarball to ${ARMS_DIR}/<name>, re-sign it and repair the stdlib pkgimage
# checksums the signing invalidated, exactly as test_julia.sh does for the build under
# test; both arms go through this so neither carries the cost of stale stdlib caches.
install_julia() {
    local tarball="$1" name="$2"
    local dir="${ARMS_DIR}/${name}"
    mkdir -p "${dir}"
    tar -C "${dir}" --strip-components=1 -zxf "${tarball}"
    .buildkite/utilities/macos/codesign.sh "${dir}"
    JULIA_DEBUG=all "${dir}/bin/julia" .buildkite/utilities/update_stdlib_pkgimage_checksums.jl
    echo "${name}: $("${dir}/bin/julia" --startup-file=no -e 'print(VERSION, "  ", Base.GIT_VERSION_INFO.commit)')"
}

# The base tarball of a commit: staged by julia-ci below the commit sha, already promoted
# to the nightlies, or staged by julia-pr when the commit is on a pull request's branch.
# All are readable anonymously.
fetch_base_build() {
    local commit="$1" out="$2"
    local short="${commit:0:${SHORT_COMMIT_LENGTH}}"
    local name="julia-${short}-${BASE_OS}-${ARCH}.tar.gz"
    local url
    for url in "https://${TTFX_BASE_STAGING_BUCKET}.s3.amazonaws.com/${S3_BUCKET_PREFIX}/${commit}/${name}" \
               "${TTFX_NIGHTLIES_URL}/${S3_BUCKET_PREFIX}/${BASE_OS}/${ARCH}/${MAJMIN}/${name}" \
               "https://${TTFX_BASE_PR_STAGING_BUCKET}.s3.amazonaws.com/${S3_BUCKET_PREFIX}/${commit}/${name}"; do
        if curl -fsSL --retry 3 -o "${out}" "${url}"; then
            echo "downloaded ${url}"
            return 0
        fi
    done
    return 1
}

# The nearest first-parent ancestor of a commit (itself included) that julia-ci built.
# Buildkite ignores a push whose commit message says [ci skip] or [skip ci], so such a
# commit has no build of its own to compare against.
nearest_built_commit() {
    git rev-list --first-parent --max-count=1 --invert-grep -E \
        --grep='\[(ci[ -]skip|skip[ -]ci)\]' "$1"
}

# JuliaLang/julia, from https://github.com/JuliaLang/julia.git or git@github.com:JuliaLang/julia.git.
# The self-test pipeline's BUILDKITE_REPO is this repository while the commits it builds
# are julia's, so anything that is not a julia repository falls back to upstream.
github_repo() {
    local r="${BUILDKITE_REPO:-}"
    r="${r#*github.com}"
    r="${r#[:/]}"
    r="${r%.git}"
    r="${r%/}"
    if [[ "${r}" != */julia ]]; then
        r="JuliaLang/julia"
    fi
    echo "${r}"
}
TTFX_GITHUB_REPO="${TTFX_GITHUB_REPO:-$(github_repo)}"

PUBLISHED_RELEASES_URL="${TTFX_RELEASES_URL}"
PUBLISHED_LATEST_RELEASE_API="${TTFX_LATEST_RELEASE_API}"
PUBLISHED_VERSIONS_URL="${TTFX_VERSIONS_URL}"
PUBLISHED_NIGHTLIES_URL="${TTFX_NIGHTLIES_URL}"
PUBLISHED_GITHUB_REPO="${TTFX_GITHUB_REPO}"
# shellcheck source=SCRIPTDIR/../published_julia.sh
source .buildkite/utilities/published_julia.sh

if [[ -n "${TTFX_RELEASE}" ]]; then
    published=0
    download_published_julia "${TTFX_RELEASE}" "${TTFX_DIR}/release.tar.gz" || published=$?
    case "${published}" in
        0) TTFX_RELEASE="${PUBLISHED_VERSION}" ;;
        2) exit 0 ;;
        *) exit 1 ;;
    esac
    install_julia "${TTFX_DIR}/release.tar.gz" head
    HEAD_NOTE="julia ${TTFX_RELEASE}"
else
    echo "--- Download the julia build under test (${SHORT_COMMIT})"
    buildkite-agent artifact download --step "build_${TRIPLET}" "${UPLOAD_FILENAME}.tar.gz" .
    install_julia "${UPLOAD_FILENAME}.tar.gz" head
    # shellcheck source=SCRIPTDIR/../build_note.sh
    source .buildkite/utilities/build_note.sh
    HEAD_NOTE="$(build_note)"
fi
HEAD_JULIA="${ARMS_DIR}/head/bin/julia"

MODE="standalone"
ARMS=( "head=${ARMS_DIR}/head" )
BASE_NOTE=""
# Only julia-pr builds a pull request of julia itself. The self-test pipeline's builds are
# pull requests of this repository measuring a julia master commit; there the parent
# commit stands in for the merge-base, so the comparison path is exercised too. Either
# way, a base that is a [ci skip] commit gives way to its nearest ancestor that was built.
MERGE_BASE=""
# The self-test compares two julia master commits, which no pull request here changes: a
# regression between them, or a parent without a build, exits SELF_TEST_INCONCLUSIVE, on
# which ttfx_macos.yml soft-fails. Anything else (a broken script or tool) still fails.
SELF_TEST=false
SELF_TEST_INCONCLUSIVE=75
if [[ -n "${TTFX_RELEASE}" ]]; then
    : # a release stands alone
elif [[ "${TTFX_BASE}" == "commit" ]]; then
    BASE_BRANCH="${BUILDKITE_BRANCH:-master}"
    MERGE_BASE="$(git rev-parse HEAD)"
    echo "--- Comparing against the regular ${BASE_BRANCH} build of this commit"
elif [[ "${TTFX_BASE}" == "src" ]]; then
    echo "--- Fetch the from-source build of the merge-base"
    # shellcheck source=SCRIPTDIR/../src_merge_base.sh
    source .buildkite/utilities/src_merge_base.sh
    fetch_src_merge_base "${TTFX_DIR}/base.tar.gz"
    echo "merge-base: ${MERGE_BASE}"
    MODE="compare"
    BASE_NOTE="the ${BASE_BRANCH} merge-base built from source"
    install_julia "${TTFX_DIR}/base.tar.gz" base
    ARMS=( "base=${ARMS_DIR}/base" "head=${ARMS_DIR}/head" )
elif [[ "${BUILDKITE_PIPELINE_SLUG:-}" == "julia-pr" && "${BUILDKITE_PULL_REQUEST:-false}" != "false" ]]; then
    BASE_BRANCH="${BUILDKITE_PULL_REQUEST_BASE_BRANCH:-master}"
    echo "--- Find the merge-base with ${BASE_BRANCH}"
    git fetch --no-tags --quiet "${BUILDKITE_REPO}" "refs/heads/${BASE_BRANCH}"
    MERGE_BASE="$(git merge-base HEAD FETCH_HEAD)"
    echo "merge-base: ${MERGE_BASE}"
elif [[ "${BUILDKITE_PIPELINE_SLUG:-}" == julia-buildkite* ]]; then
    BASE_BRANCH="master"
    MERGE_BASE="$(git rev-parse HEAD^)"
    SELF_TEST=true
    echo "--- Self-test: comparing against the parent commit ${MERGE_BASE}"
fi
base_unavailable_status=1
if [[ "${SELF_TEST}" == true ]]; then
    base_unavailable_status="${SELF_TEST_INCONCLUSIVE}"
fi
if [[ -n "${MERGE_BASE}" && "${TTFX_BASE}" != "src" ]]; then
    MODE="compare"
    built="$(nearest_built_commit "${MERGE_BASE}")"
    if [[ -n "${built}" && "${built}" != "${MERGE_BASE}" ]]; then
        echo "${MERGE_BASE:0:10} is a [ci skip] commit, never built; comparing against ${built}"
        MERGE_BASE="${built}"
    fi

    echo "--- Fetch the ${BASE_BRANCH} build of the merge-base"
    # julia-ci stages the tarball as soon as the merge-base's build job finishes, so a
    # merge-base pushed recently may still be building: wait for it, up to
    # TTFX_BASE_WAIT_MINUTES, since this job holds a macOS agent the whole time. There is
    # no substitute base: when the wait runs out, or that commit's build failed or was
    # never started, the job fails and says why. The build state comes from the commit
    # statuses on GitHub, asked every fifth minute to stay well inside the anonymous API
    # rate limit.
    poll=0
    state="pending"
    deadline=$(( $(date +%s) + TTFX_BASE_WAIT_MINUTES * 60 ))
    until fetch_base_build "${MERGE_BASE}" "${TTFX_DIR}/base.tar.gz"; do
        if (( poll % 5 == 0 )); then
            state="$("${HEAD_JULIA}" --startup-file=no "${TTFX_UTILS}/ttfx_build_state.jl" "${TTFX_GITHUB_REPO}" "${MERGE_BASE}")"
        fi
        poll=$(( poll + 1 ))
        case "${state}" in
            pending|unknown)
                if (( $(date +%s) >= deadline )); then
                    echo "^^^ +++"
                    echo "The ${BASE_BRANCH} build of the merge-base ${MERGE_BASE:0:10} was not ready after ${TTFX_BASE_WAIT_MINUTES} minutes (state: ${state}); retry this job once it is" >&2
                    exit "${base_unavailable_status}"
                fi
                echo "$(date -u +%H:%M:%S)  build of ${MERGE_BASE:0:10} not staged yet (${state}); waiting"
                sleep 60
                ;;
            *)
                # success with nothing to fetch: expired from both locations; failure or
                # none: not coming
                echo "^^^ +++"
                echo "No ${BASE_BRANCH} build of the merge-base ${MERGE_BASE:0:10} to compare against (its build: ${state})" >&2
                exit "${base_unavailable_status}"
                ;;
        esac
    done
    if [[ "${TTFX_BASE}" == "commit" ]]; then
        BASE_NOTE="the regular ${BASE_BRANCH} build of the same commit"
    else
        BASE_NOTE="the ${BASE_BRANCH} build of the merge-base"
    fi
    install_julia "${TTFX_DIR}/base.tar.gz" base
    ARMS=( "base=${ARMS_DIR}/base" "head=${ARMS_DIR}/head" )
fi

echo "--- Check out the TTFX snippets (${TTFX_SNIPPETS_REPO} @ ${TTFX_SNIPPETS_REF})"
git clone --quiet --depth 1 --branch "${TTFX_SNIPPETS_REF}" "${TTFX_SNIPPETS_REPO}" "${TTFX_DIR}/snippets"
SNIPPETS_COMMIT="$(git -C "${TTFX_DIR}/snippets" rev-parse HEAD)"
echo "snippets commit: ${SNIPPETS_COMMIT}"

echo "--- Benchmark (${MODE})"
bench_args=()
if [[ "${TTFX_EXCLUDE}" != "none" ]]; then
    bench_args=( --exclude "${TTFX_EXCLUDE}" )
fi
if [[ "${TTFX_STDLIBS}" == "on" ]]; then
    bench_args+=( --stdlibs )
fi
if [[ "${TTFX_PRECOMPILE_ONCE}" == "on" ]]; then
    bench_args+=( --precompile-once )
fi
if [[ "${TTFX_COUNTERS}" == "on" ]]; then
    bench_args+=( --counters )
fi
"${HEAD_JULIA}" --startup-file=no "${TTFX_UTILS}/ttfx_bench.jl" \
    --tasks "${TTFX_DIR}/snippets/tasks" ${bench_args[@]+"${bench_args[@]}"} \
    --depot "${TTFX_DIR}/depot" --workdir "${TTFX_DIR}/work" --logdir "${TTFX_DIR}/logs" \
    --blocks "${TTFX_BLOCKS}" --repeats "${TTFX_REPEATS}" \
    --startup "${TTFX_STARTUP_RUNS}" --startup-results "${TTFX_DIR}/startup.json" \
    --results "${TTFX_DIR}/results.json" --meta "${TTFX_DIR}/results-meta.json" \
    --tracedir "${TTFX_DIR}/trace" --snippets-commit "${SNIPPETS_COMMIT}" \
    "${ARMS[@]}" 2>&1 | tee "${TTFX_DIR}/benchmark.log"

echo "+++ Report"
# perf.julialang.org gathers every measurement of a julia pull request or commit on one page
PERF_REF=""
if [[ "${BUILDKITE_PIPELINE_SLUG:-}" == "julia-pr" && "${BUILDKITE_PULL_REQUEST:-false}" != "false" ]]; then
    PERF_REF="${BUILDKITE_PULL_REQUEST}"
elif [[ "${BUILDKITE_PIPELINE_SLUG:-}" == "julia-ci" && -z "${TTFX_RELEASE}" ]]; then
    PERF_REF="$(git rev-parse HEAD)"
fi
compare_args=( --results "${TTFX_DIR}/results.json" --startup "${TTFX_DIR}/startup.json" --meta "${TTFX_DIR}/results-meta.json"
               --head head --report "${TTFX_DIR}/report.md" --json "${TTFX_DIR}/compare.json"
               --title "TTFX benchmarks (${HEAD_NOTE})" --url "${BUILDKITE_BUILD_URL:-}#${BUILDKITE_JOB_ID:-}" )
if [[ -n "${PERF_REF}" ]]; then
    compare_args+=( --perf-url "https://perf.julialang.org/?tab=commit&c=${PERF_REF}" )
fi
if [[ "${MODE}" == "compare" ]]; then
    compare_args+=( --base base --base-note "${BASE_NOTE}" )
fi
set +e
"${HEAD_JULIA}" --startup-file=no "${TTFX_UTILS}/ttfx_compare.jl" "${compare_args[@]}"
verdict=$?
set -e
# A comparison is annotated only when it has differences to show (exit 3: improvements,
# exit 1: regressions); a clean comparison leaves only the green status and the report
# artifact. The standalone summary is always shown.
annotate() {
    buildkite-agent annotate --context "ttfx-${TRIPLET}" --style "$1" < "${TTFX_DIR}/report.md" || true
}
case "${verdict}" in
    0)
        if [[ "${MODE}" == "standalone" ]]; then
            annotate "info"
        fi
        exit 0
        ;;
    3)
        annotate "success"
        exit 0
        ;;
    1)
        annotate "error"
        # ttfx_compare.jl also exits 1 when it throws; only a finished comparison has a verdict
        if [[ "${SELF_TEST}" == true ]] && grep -q '"verdict": "regression"' "${TTFX_DIR}/compare.json" 2>/dev/null; then
            exit "${SELF_TEST_INCONCLUSIVE}"
        fi
        exit 1
        ;;
    *)
        annotate "warning"
        exit "${verdict}"
        ;;
esac
