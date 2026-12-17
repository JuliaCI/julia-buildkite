#!/usr/bin/env bash

# This script performs the basic steps needed to build Julia from source
# It requires the following environment variables to be defined:
#  - TRIPLET
#  - MAKE_FLAGS
set -euo pipefail

# Settle the job's width before anything derives a value from JULIA_CPU_THREADS.
# shellcheck source=SCRIPTDIR/width.sh
source .buildkite/utilities/width.sh

# First, get things like `SHORT_COMMIT`, `JULIA_CPU_TARGET`, `UPLOAD_TARGETS`, etc...
# shellcheck source=SCRIPTDIR/build_envs.sh
source .buildkite/utilities/build_envs.sh
# shellcheck source=SCRIPTDIR/word.sh
source .buildkite/utilities/word.sh

# Build jobs emit the sysimage from one process, so use the full CPU budget.
export JULIA_IMAGE_THREADS="${JULIA_CPU_THREADS}"
# Julia 1.14+ shares a single CPU-thread budget across the parallel precompile
# workers of the stdlib pkgimage phase via a jobserver (JuliaLang/julia#61958);
# size it to this runner's allotment so the workers don't oversubscribe the machine.
export JULIA_PRECOMPILE_THREADS="${JULIA_CPU_THREADS}"

echo "--- Print software versions"
uname -a
echo
cc -v
echo
ld -v
echo
buildkite-agent --version

# Builds that compile LLVM from source (optimized and `USE_BINARYBUILDER=0` builds) may
# need a newer CMake than the rootfs has, and the macOS agents have none.
# Upstream publishes no 32-bit x86 CMake binaries, so i686 keeps the rootfs' own, and
# download_cmake.sh has no Windows binaries, so Windows uses the image's.
if [[ "${ARCH?}" != "i686" && "${OS?}" != windows* ]] &&
   [[ ",${MAKE_FLAGS-}," == *,USE_BINARYBUILDER=0,* || -n "${JULIA_CI_BUILD_MODE-}" ]]; then
    echo "--- Update CMake"
    contrib/download_cmake.sh
fi

echo "--- Collect make options"
# These are the flags we'll provide to `make`
MFLAGS=()

# If we have the option, let's use `--output-sync`
#if ${MAKE} --help | grep output-sync >/dev/null 2>/dev/null; then
#    MFLAGS+=( "--output-sync" )
#fi

# Always use this much parallelism
MFLAGS+=( "-j${JULIA_CPU_THREADS:?}")

# Add a few default flags to our make flags:
MFLAGS+=( "VERBOSE=1" )
# Taken from https://stackoverflow.com/a/4024263
verlte() {
    printf '%s\n' "$1" "$2" | sort -C -V
}
verlt() {
    ! verlte "$2" "$1"
}
if verlt "1.12" "$(cat VERSION)"; then
    MFLAGS+=( "TAGGED_RELEASE_BANNER=Official https://julialang.org release" )
else
    # Keep trailing slash for compatability. The slash was removed in 1.12 with https://github.com/JuliaLang/julia/pull/53978
    MFLAGS+=( "TAGGED_RELEASE_BANNER=Official https://julialang.org/ release" )
fi
MFLAGS+=( "JULIA_CPU_TARGET=${JULIA_CPU_TARGET}" )
# Shown as `+opt` after the version in the banner and `versioninfo()`. It is in MFLAGS,
# not left to contrib/optimized, so the later make calls (binary-dist, ...) agree with the
# build on build_h.jl. Julia versions without JULIA_BUILD_VARIANT ignore it.
if [[ "${JULIA_CI_BUILD_MODE-}" == "opt" ]]; then
    MFLAGS+=( "JULIA_BUILD_VARIANT=opt" )
fi

# Finish off with any extra make flags from the `.arches` file
IFS=',' read -ra ARCHES_FLAGS <<<"${MAKE_FLAGS}"
MFLAGS+=( "${ARCHES_FLAGS[@]}" )

# Only the tarballs julia-publish ships carry the HTML manual. Pull request builds,
# and variants with no row in any upload_*.arches file (profiling, MMTk), skip
# building it (JULIA_INSTALL_DOCS=0; older Julia trees ignore the flag). The doctest
# job still builds the manual on every pipeline.
SHIPS_HTML_DOCS=false
if [[ "${BUILDKITE_PIPELINE_SLUG-}" != "julia-pr" ]] && triplet_in_arches upload; then
    SHIPS_HTML_DOCS=true
fi
if [[ "${SHIPS_HTML_DOCS}" != "true" ]]; then
    MFLAGS+=( "JULIA_INSTALL_DOCS=0" )
fi

# Official distributions, including releases, provide these in a companion archive.
# Keep this after ARCHES_FLAGS so a build cannot accidentally bundle them as well.
MFLAGS+=( "JULIA_CHECK_BOUNDS_PKGIMAGES=0" )

echo "Make Options:"
for FLAG in "${MFLAGS[@]}"; do
    echo " -> ${FLAG}"
done

# A build that unwinds with framehop and builds framehopunwind from source (aarch64
# `USE_BINARYBUILDER=0`) needs cargo, which the macOS agents and most rootfs images lack.
# Julia versions without contrib/download_rust.sh have no framehop.
if [[ -x contrib/download_rust.sh ]] && ! command -v cargo > /dev/null; then
    FRAMEHOP_VARS="$(${MAKE} -s "${MFLAGS[@]}" print-USE_FRAMEHOP print-USE_BINARYBUILDER_FRAMEHOPUNWIND 2>/dev/null || true)"
    if grep -qx "USE_FRAMEHOP=1" <<<"${FRAMEHOP_VARS}" &&
       grep -qx "USE_BINARYBUILDER_FRAMEHOPUNWIND=0" <<<"${FRAMEHOP_VARS}"; then
        echo "--- Download Rust"
        contrib/download_rust.sh
    fi
fi

# Stream-filter the build log, rewriting the build dir to [buildroot].  On Windows
# the buildkite agent has no PTY, so this pipe is block-buffered: a long, nearly
# silent step (e.g. the ~25 min libjulia-codegen.dll link) produces no visible
# output until the buffer fills, making the build look hung.  GNU sed -u flushes
# per line so the log streams live.  (BSD sed on macOS has no -u, and unix jobs run
# under a PTY anyway, so only Windows needs this.)
filter_buildroot() {
    if [[ "${TRIPLET}" == *mingw* ]]; then
        sed -u "s|$(pwd)|[buildroot]|g"
    else
        sed "s|$(pwd)|[buildroot]|g"
    fi
}

if [[ "${JULIA_CI_BUILD_MODE-}" == "opt" ]]; then
    echo "--- Build Julia (optimized: PGO+LTO, plus BOLT where supported)"
    echo "Note: The log stream is filtered. [buildroot] replaces pwd $(pwd)"
    # Let Julia choose the platform's optimizations and build into the checkout
    # for the version checks and packaging below.
    OPT_MAKE=( "${MAKE}" -C contrib/optimized "${MFLAGS[@]}" "STAGE2_BUILD=$(pwd)" )
    # Keep packaging from replacing the source-built LLVM tools with BinaryBuilder's.
    export USE_BINARYBUILDER_LLVM=0
    "${OPT_MAKE[@]}" all 2>&1 | filter_buildroot

    echo "--- [opt] Upload profile data to buildkite"
    PROFILE_ARTIFACTS=$("${OPT_MAKE[@]}" --no-print-directory print-profile-artifacts)
    # The makefile returns whitespace-separated paths/globs relative to the checkout.
    for ARTIFACT in ${PROFILE_ARTIFACTS}; do
        buildkite-agent artifact upload "${ARTIFACT}"
    done

    echo "--- [opt] Delete pre-BOLT library originals"
    "${OPT_MAKE[@]}" delete-originals
elif [[ -n "${JULIA_CI_BUILD_MODE-}" ]]; then
    echo "ERROR: unknown JULIA_CI_BUILD_MODE '${JULIA_CI_BUILD_MODE}'" >&2
    exit 1
else
    echo "--- Build Julia"
    echo "Note: The log stream is filtered. [buildroot] replaces pwd $(pwd)"
    BUILD_TARGETS=( default )
    PRECOMPILE_THREADS="${JULIA_PRECOMPILE_THREADS}"
    # Where Julia can build the bounds-checked stdlib caches without the normal ones,
    # precompile both at the same time; the companion archive below then only packages
    # them. Both precompile processes get their own jobserver, so split the budget.
    if [[ "${HAS_CHECKBOUNDS_PKGIMAGES}" == "true" ]] && grep -q '^stdlibs-cache-checkbounds:' Makefile; then
        BUILD_TARGETS+=( stdlibs-cache-checkbounds )
        PRECOMPILE_THREADS=$(( JULIA_CPU_THREADS > 1 ? JULIA_CPU_THREADS / 2 : 1 ))
    fi
    JULIA_PRECOMPILE_THREADS="${PRECOMPILE_THREADS}" ${MAKE} "${MFLAGS[@]}" "${BUILD_TARGETS[@]}" 2>&1 | filter_buildroot
fi


echo "--- Check that the working directory is clean"
if [ -n "$(git status --short)" ]; then
    echo "ERROR: The working directory is dirty." >&2
    echo "Output of git status:" >&2
    git status
    exit 1
fi

echo "--- Print Julia version info"
# use `JULIA_BINARY` since it has the `.exe` extension already determined,
# but strip off the first directory and replace it with `usr` since we haven't installed yet.
JULIA_EXE="./usr/${JULIA_BINARY#*/}"
${JULIA_EXE} -e 'using InteractiveUtils; InteractiveUtils.versioninfo()'

echo "--- Quick consistency checks"
${JULIA_EXE} -e "import Test; Test.@test Sys.ARCH == :${ARCH:?}"
${JULIA_EXE} -e "import Test; Test.@test Sys.WORD_SIZE == ${EXPECTED_WORD_SIZE:?}"

echo "--- Show build stats"
echo "Note: The log stream is filtered. [buildroot] replaces pwd $(pwd)"
${MAKE} "${MFLAGS[@]}" build-stats 2>&1 | filter_buildroot

echo "--- Create build artifacts"
if [[ "${OS}" == macos* ]]; then
    # On macOS, also assemble the unsigned Julia.app (see the staging step below). The
    # contrib/mac/app rule runs binary-dist and unpacks its tarball into the .app,
    # so build both with that one call: running binary-dist first made the .app rule
    # install everything and build the HTML docs a second time. Pass the same MFLAGS as
    # the main build (esp. TAGGED_RELEASE_BANNER), otherwise build_h.jl regenerates with a
    # different banner and forces a full system-image rebuild. The rule's target is the .app
    # directory, so remove any earlier one, or make would skip it and binary-dist with it.
    rm -rf "contrib/mac/app/dmg/${MAC_APP_NAME?}"
    MACOS_CODESIGN_IDENTITY="" ${MAKE} "${MFLAGS[@]}" -C contrib/mac/app \
        "APP_NAME=${MAC_APP_NAME?}" "dmg/${MAC_APP_NAME}"
else
    ${MAKE} "${MFLAGS[@]}" binary-dist
fi

# Rename the build artifact in case we want to name it differently, as is the case on `musl`.
if [[ "${JULIA_BINARYDIST_FILENAME}.tar.gz" != "${UPLOAD_FILENAME}.tar.gz" ]]; then
    mv "${JULIA_BINARYDIST_FILENAME}.tar.gz" "${UPLOAD_FILENAME}.tar.gz"
fi

echo "--- Upload build artifacts to buildkite"
# Other jobs in this build (tests, misc checks) consume the tarball as a
# buildkite artifact.
buildkite-agent artifact upload "${UPLOAD_FILENAME}.tar.gz"

# A pull request's merge-base built from source (build_julia_merge_base.sh) is not this
# build's commit, so it is not staged
if [[ "${SKIP_STAGING:-}" == "true" ]]; then
    echo "--- Not staging: SKIP_STAGING is set"
    exit 0
fi

echo "--- Stage unsigned tarball to s3://${STAGING_TARGET}.tar.gz"
# Stage straight from the build job (no relay through buildkite artifacts):
# a write-once upload to this pipeline's ephemeral staging bucket, gated by
# this build's commit sha. The untrusted `stage` role can do nothing else.
# shellcheck source=SCRIPTDIR/aws_oidc.sh
source .buildkite/utilities/aws_oidc.sh stage
# shellcheck source=SCRIPTDIR/upload_to_s3.sh
source .buildkite/utilities/upload_to_s3.sh
# The staging buckets disable object ACLs (public read via bucket policy)
UPLOAD_TO_S3_ACL=none upload_to_s3 "${UPLOAD_FILENAME}.tar.gz" "${STAGING_TARGET}.tar.gz"

# macOS: stage the Julia.app assembled above too. The build runs on a Mac,
# so contrib/mac/app's tooling (osacompile, etc.) is available; the trusted
# publish step then only has to codesign + repackage the .app into the signed
# .dmg -- it needs no app-building tools and no Mac. The .app is staged
# UNSIGNED (MACOS_CODESIGN_IDENTITY is unset) under a separate key; the tree
# tarball above is unchanged (test jobs still consume it).
if [[ "${OS}" == macos* ]]; then
    echo "--- [mac] Pack the unsigned Julia.app"
    tar zcf "${UPLOAD_FILENAME}.app.tar.gz" -C contrib/mac/app/dmg "${MAC_APP_NAME}"
    echo "--- [mac] Stage the unsigned .app to s3://${STAGING_TARGET}.app.tar.gz"
    UPLOAD_TO_S3_ACL=none upload_to_s3 "${UPLOAD_FILENAME}.app.tar.gz" "${STAGING_TARGET}.app.tar.gz"
fi

# Do this after all binary-dist invocations (including the macOS .app build):
# binary-dist removes existing julia-*.tar.gz files.
if [[ "${HAS_CHECKBOUNDS_PKGIMAGES}" == "true" ]]; then
    echo "--- Build bounds-checked stdlib companion archive"
    ${MAKE} "${MFLAGS[@]}" checkbounds-pkgimages
    if [[ "${JULIA_BINARYDIST_FILENAME}" != "${UPLOAD_FILENAME}" ]]; then
        mv "${JULIA_BINARYDIST_FILENAME}.checkbounds.tar.gz" "${UPLOAD_FILENAME}.checkbounds.tar.gz"
    fi
    buildkite-agent artifact upload "${UPLOAD_FILENAME}.checkbounds.tar.gz"
    UPLOAD_TO_S3_ACL=none upload_to_s3 "${UPLOAD_FILENAME}.checkbounds.tar.gz" "${STAGING_TARGET}.checkbounds.tar.gz"
fi

# A soft-failing build that is published uploads its own publish trigger, now
# that everything is staged: Buildkite counts a soft failure as done, so a
# static trigger would publish a build that failed or was stopped, and not
# one whose retry passed (see publish_group_text in render_launch_pipeline.py).
if [[ -n "${PUBLISH_TRIGGER:-}" ]]; then
    echo "--- Upload the publish trigger"
    MARKER="publish-trigger-uploaded-${TRIPLET}"
    STATUS=0
    buildkite-agent meta-data exists "${MARKER}" || STATUS=$?
    if [[ "${STATUS}" == 0 ]]; then
        echo "An earlier attempt of this job already uploaded it"
    elif [[ "${STATUS}" == 100 ]]; then
        # Should the job die between these two, a retry fails on the trigger's
        # duplicate key; the trigger itself is in the build already.
        base64 -d <<<"${PUBLISH_TRIGGER}" | buildkite-agent pipeline upload
        buildkite-agent meta-data set "${MARKER}" true
    else
        echo "ERROR: could not query build meta-data (exit ${STATUS})" >&2
        exit 1
    fi
fi
