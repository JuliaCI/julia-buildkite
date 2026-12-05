# Benchmark driver for the TTFX CI job: runs Julia-TTFX-Snippets tasks under one or more
# julia builds ("arms"), interleaved, and writes one record per task, arm and block.
# Derived from analysis/benchmark.jl in IanButterworth/Julia-TTFX-Snippets, with juliaup
# channels replaced by install trees so it runs on an agent.
#
#   julia --startup-file=no ttfx_bench.jl [options] LABEL=/path/to/julia-tree ...
#
#   --tasks DIR          the snippets checkout's tasks/ directory (required)
#   --exclude FILE       Package/Task names to skip, one per line, # comments
#   --depot DIR          depot shared by every arm: packages and artifacts are reused,
#                        compiled code is cleared before every sample (default: temporary)
#   --workdir DIR        per-arm copies of the task projects go here (default: temporary)
#   --logdir DIR         full output of every failed subprocess is kept here
#   --stdlibs            also run each task once per sample in a copy of its project that has
#                        every stdlib as a dependency, with all of them loaded before `__t1`
#   --tracedir DIR       keep the compilation trace (as --trace-compile --trace-compile-timing)
#                        of one extra, untimed run of each task script per arm, after the
#                        timed repeats of block 1, as DIR/<Package>-<Task>-<arm>.log; the
#                        same run logs invalidations
#   --blocks N           ABBA blocks: every task is measured N times per arm, the arm order
#                        reversed on alternate blocks (default 2)
#   --precompile-once    precompile each task once per arm, in block 1; later blocks load
#                        that arm's package images again and measure load and run only,
#                        unless the arms' block-1 precompile times differ by more than the
#                        precompile threshold (ttfx_metrics.jl), which only more samples can
#                        confirm. The arm order also alternates from task to task, so no
#                        arm always precompiles first
#   --repeats N          task script runs per sample; the first is the cold one, later ones
#                        may hit caches it populated (default 3)
#   --counters           also record retired instructions and CPU cycles (macOS only): of the
#                        precompile's whole process tree, of the load and run phases of
#                        one more untimed run of each task script per sample, and of julia's
#                        startup
#   --startup N          before the tasks, time `julia -e ''`, and the REPL to its first prompt,
#                        N times each per arm and block, the arms alternating from run to run;
#                        0 skips it (default 30)
#   --startup-results F  those records (default startup.json)
#   --timeout S          wall-clock limit per subprocess, seconds (default 1800)
#   --results FILE       records (default results.json)
#   --meta FILE          provenance (default results-meta.json)
#   --snippets-commit X  recorded in the metadata
#
# Records: {arm, package, task, block, order, status, error, precompile_time, load_times,
# run_times, total_times, load_stats, run_stats, load_times_gcoff, run_times_gcoff,
# total_times_gcoff, load_stats_gcoff, run_stats_gcoff, gc_after_load, error_gcoff,
# invalidations, packages_hash, precompile_time_stdlibs, load_times_stdlibs, run_times_stdlibs,
# total_times_stdlibs, load_stats_stdlibs, run_stats_stdlibs, error_stdlibs, preload_times,
# precompile_counters, precompile_counters_stdlibs, load_counters, run_counters, error_counters}. `order` is the
# arm's position within the block. `preload_times` is, per repeat, the time from spawning the
# process to the script's first marker: startup, plus the little the script does before it.
# Startup records, in their own file: {arm, package = "julia", task = "startup", block,
# order, status, error, packages_hash = null, startup_times, startup_repl_times, error_repl,
# startup_instructions, startup_cycles, startup_repl_instructions, startup_repl_cycles},
# every timed run in run order. A REPL failure is kept in `error_repl` and does not affect
# `status`. The last four (--counters) are the whole process's instructions and cycles:
# of one more, untimed, `julia -e ''` beside each timed one, from its start to its exit
# (startup_counters), and of each timed REPL run when its prompt appeared.
# A task that fails on any arm finishes the current block, so every arm gets its one try,
# and skips the remaining blocks: a broken package does not cost the whole ABBA.
# The task script prints "load, run, total seconds"; the `*_times` arrays keep every
# repeat in run order, and `*_stats` what `@time` would have added for the phase: gc time
# and pauses, allocation, compilation and recompilation time (see instrument_task). The
# `precompile_time` and `precompile_time_stdlibs` are null after block 1 with
# --precompile-once, except for the tasks that precompiled again. The `*_gcoff` fields are a second set of repeats with the GC disabled for both phases and
# one forced collection between them (`gc_after_load`, seconds, excluded from both), so
# load and run can be read without GC pauses landing in them; a failure there is kept in
# `error_gcoff` and does not affect `status`. `invalidations` summarizes, in block 1 with
# --tracedir, the invalidations the trace run logs (ttfx_invalidations.jl).
# `packages_hash` identifies the resolved package versions so a comparison can tell a
# build difference from a resolution difference. The `*_stdlibs` fields are one run of the
# task in the stdlibs copy (--stdlibs); a failure there is kept in `error_stdlibs` and does
# not affect `status`. `precompile_time_stdlibs` is the precompile of that copy after the
# task's own, so mostly the extensions the stdlibs trigger. The `*_counters` fields
# (--counters) are retired instructions and CPU cycles, which follow the work done rather
# than how long the machine took over it: `precompile_counters` and its `_stdlibs` twin
# those of every process of the precompile (see TreeCounters), `load_counters` and
# `run_counters` those of the phases of one more cold run of the task script (see
# counter_run); a failure of that run is kept in `error_counters` and does not affect
# `status`.

using Dates, Printf, SHA, TOML
include(joinpath(@__DIR__, "ttfx_json.jl"))
using .TTFXJSON
include(joinpath(@__DIR__, "ttfx_metrics.jl"))

struct Arm
    label::String
    root::String
    julia::String
end

struct TaskInfo
    dir::String
    package::String
    task::String
end

function parse_args(args)
    opts = Dict{String,Any}(
        "tasks" => nothing, "exclude" => nothing, "depot" => nothing, "workdir" => nothing, "logdir" => nothing,
        "tracedir" => nothing, "stdlibs" => false, "precompile-once" => false, "counters" => false,
        "blocks" => "2", "repeats" => "3", "timeout" => "1800", "startup" => "30",
        "startup-results" => "startup.json", "results" => "results.json", "meta" => "results-meta.json", "snippets-commit" => "")
    arms = Arm[]
    i = 1
    while i <= length(args)
        a = args[i]
        if startswith(a, "--")
            key = a[3:end]
            haskey(opts, key) || error("unknown option $a")
            if opts[key] === false
                opts[key] = true
                i += 1
                continue
            end
            i += 1
            i <= length(args) || error("$a needs a value")
            opts[key] = args[i]
        else
            m = match(r"^([A-Za-z0-9_.+-]+)=(.+)$", a)
            m === nothing && error("expected LABEL=/path/to/julia-tree, got $(repr(a))")
            root = abspath(m.captures[2])
            julia = joinpath(root, "bin", "julia")
            isfile(julia) || error("no julia at $julia")
            push!(arms, Arm(m.captures[1], root, julia))
        end
        i += 1
    end
    isempty(arms) && error("no arms given")
    opts["tasks"] === nothing && error("--tasks is required")
    return opts, arms
end

function find_tasks(tasks_dir::String)::Vector{TaskInfo}
    tasks = TaskInfo[]
    for (root, _, files) in walkdir(tasks_dir)
        if "task.jl" ∈ files && "Project.toml" ∈ files
            parts = splitpath(relpath(root, tasks_dir))
            length(parts) == 3 || continue  # letter/package/task-name
            push!(tasks, TaskInfo(root, parts[2], parts[3]))
        end
    end
    return sort!(tasks, by = t -> (t.package, t.task))
end

# Every task but the excluded ones; also returns excluded names the checkout no longer has.
function select_tasks(all::Vector{TaskInfo}, excludefile::Union{Nothing,String})
    excludefile === nothing && return all, String[]
    excluded = String[]
    for line in eachline(excludefile)
        name = strip(first(split(line, '#')))
        isempty(name) || push!(excluded, name)
    end
    names = Set(t.package * "/" * t.task for t in all)
    return filter(t -> (t.package * "/" * t.task) ∉ excluded, all), filter(n -> n ∉ names, excluded)
end

# Compiled code and the JIT object cache go before every sample, so every sample of every
# arm starts from the same cold state; packages and artifacts stay.
function clear_compiled!(depot::String)
    for sub in ("compiled", "cache")
        d = joinpath(depot, sub)
        isdir(d) && rm(d; recursive = true)
    end
end

# With --precompile-once an arm's package images are moved aside between its samples, and
# moved back into the depot for the next one, so the other arm's samples start cold.
function stash_compiled!(depot::String, stash::String)
    rm(stash; recursive = true, force = true)
    d = joinpath(depot, "compiled")
    isdir(d) || return
    mkpath(dirname(stash))
    mv(d, stash)
end

function restore_compiled!(depot::String, stash::String)
    clear_compiled!(depot)
    isdir(stash) && mv(stash, joinpath(depot, "compiled"))
end

# Whether block-1 precompile times differ by enough that the comparison could call it a
# regression or an improvement, which needs every block to agree. Otherwise one sample per
# arm decides the same as more would.
function precompile_differs(times)
    m = only(filter(m -> m.key == "precompile", METRICS))
    lo, hi = extrema(times)
    return hi / lo > 1 + m.threshold && hi - lo >= m.floor
end

# Only the JIT object cache, so a second set of repeats starts as cold as the first did
# without precompiling again.
function clear_objcache!(depot::String)
    d = joinpath(depot, "cache")
    isdir(d) && rm(d; recursive = true)
end

# The depot goes first, followed by the arm's own stdlib caches. The default depot path
# is deliberately not appended: the agent user's ~/.julia could otherwise supply
# packages and compiled code from earlier jobs to one arm and not the other.
function arm_env(arm::Arm, depot::String)
    sep = Sys.iswindows() ? ';' : ':'
    depot_path = join([depot, joinpath(arm.root, "local", "share", "julia"),
                       joinpath(arm.root, "share", "julia")], sep)
    return ("JULIA_DEPOT_PATH" => depot_path,)
end

# Retired instructions and CPU cycles (--counters). Only macOS has them here: on Apple
# silicon the kernel counts both for every thread, and a process may read its own and
# those of any process of its user without privileges, which the agents' sandbox allows.
# `proc_pid_rusage` fills a `struct rusage_info_v4` (sys/resource.h) with a process's
# totals over all its threads, those that have exited included: a 16-byte uuid followed
# by 64-bit fields, of which these words (1-based) are read.
const COUNTERS = Ref(false)
const RUSAGE_INFO_V4 = 4
const RI_WORDS, RI_START, RI_INSTRUCTIONS, RI_CYCLES = 37, 11, 32, 33

function process_counters!(buf::Vector{UInt64}, pid::Integer)
    ccall(:proc_pid_rusage, Cint, (Cint, Cint, Ptr{UInt64}), pid, RUSAGE_INFO_V4, buf) == 0 || return nothing
    return (; start = buf[RI_START], instructions = buf[RI_INSTRUCTIONS], cycles = buf[RI_CYCLES])
end

# One idle process of every arm, kept for as long as the driver runs. Starting a build
# that a live process already has mapped is less work for the kernel: about 1% of the
# instructions of `julia -e ''`, and some of its time. This driver runs on the head build,
# so without these only the head's processes had that, and every comparison put the head
# ahead of the base by as much. Each ends when its stdin closes, so when the driver exits.
const PARKED = Base.Process[]
function park!(arms::Vector{Arm})
    for arm in arms
        p = open(`$(arm.julia) --startup-file=no -e 'println(); read(stdin)'`, "r+")
        readline(p)  # it is up, with the build mapped
        process_running(p) || println("NOTE: could not keep an idle process of $(arm.label) running; its processes start a little slower than the other arms'")
        push!(PARKED, p)
    end
end

function counters_available()
    Sys.isapple() || return false
    c = process_counters!(zeros(UInt64, RI_WORDS), getpid())
    return c !== nothing && c.instructions > 0 && c.cycles > 0
end

# The instructions and cycles of a process and all its descendants. A precompile is one
# process that starts a worker per package, several at a time, and each worker a linker,
# so its wall time depends on how the work was scheduled; the instructions of all of them
# together do not. The kernel adds a child's CPU time to its parent's when it is reaped
# but not its counters, and the one total it does keep, of the launchd job, covers
# everything the host's scheduler has started. So the tree is walked every few
# milliseconds while it runs, keeping the last reading of every process: the total misses
# what each process did between its last reading and its exit, about a thousandth of a
# precompile. Readings are keyed by pid and start time, in case a pid comes round again.
struct TreeCounters
    seen::Dict{Tuple{Cint,UInt64},Tuple{UInt64,UInt64}}
    rusage::Vector{UInt64}
    pids::Vector{Cint}
    stack::Vector{Cint}
end
TreeCounters() = TreeCounters(Dict{Tuple{Cint,UInt64},Tuple{UInt64,UInt64}}(), zeros(UInt64, RI_WORDS), zeros(Cint, 4096), Cint[])
const TREE_POLL_SECONDS = 0.002

function poll!(t::TreeCounters, root::Integer)
    push!(empty!(t.stack), Cint(root))
    while !isempty(t.stack)
        pid = pop!(t.stack)
        c = process_counters!(t.rusage, pid)
        c === nothing || (t.seen[(pid, c.start)] = (c.instructions, c.cycles))
        # Returns how many pids it wrote
        n = ccall(:proc_listchildpids, Cint, (Cint, Ptr{Cint}, Cint), pid, t.pids, sizeof(t.pids))
        n > 0 && append!(t.stack, view(t.pids, 1:min(Int(n), length(t.pids))))
    end
    return t
end

function totals(t::TreeCounters)
    isempty(t.seen) && return nothing
    return (; instructions = sum(v -> Int(v[1]), values(t.seen)), cycles = sum(v -> Int(v[2]), values(t.seen)),
              processes = length(t.seen))
end

# Run a subprocess capturing stdout and stderr under `timeout` seconds. Returns
# (stdout, stderr, succeeded, timed_out). SIGINT first so a precompile driver can stop
# its workers, SIGTERM 30s later. With `tree`, the counters of the process and its
# descendants are collected into it while it runs.
function run_timed(cmd::Cmd, timeout::Float64; tree::Union{Nothing,TreeCounters} = nothing)
    err = IOBuffer()
    proc = open(pipeline(cmd; stderr = err), "r")
    poller = tree === nothing ? nothing : @async while process_running(proc)
        poll!(tree, getpid(proc))
        sleep(TREE_POLL_SECONDS)
    end
    timed_out = Ref(false)
    interrupt = Timer(timeout) do _
        timed_out[] = true
        process_running(proc) && kill(proc, Base.SIGINT)
    end
    terminate = Timer(timeout + 30) do _
        process_running(proc) && kill(proc)
    end
    out = try
        read(proc, String)
    finally
        close(interrupt); close(terminate)
    end
    wait(proc)
    poller === nothing || wait(poller)
    wait_script_caches(cmd)
    return out, String(take!(err)), success(proc) && !timed_out[], timed_out[]
end

# Julia's script cache (JuliaLang/julia#65489) leaves a detached process behind a script run,
# which writes the cache into the depot after the run exits and holds a lock on its
# `ScriptCache_*.lock` file until it is done. Waiting for it keeps it from sharing the CPU with
# the next sample, and from writing into a depot that is being cleared.
function wait_script_caches(cmd::Cmd)
    env = something(cmd.env, String[])
    i = findfirst(e -> startswith(e, "JULIA_DEPOT_PATH="), env)
    i === nothing && return
    depot = first(split(chopprefix(env[i], "JULIA_DEPOT_PATH="), Sys.iswindows() ? ';' : ':'))
    compiled = joinpath(depot, "compiled")
    isdir(compiled) || return
    deadline = time() + 600
    for dir in readdir(compiled; join = true), f in (isdir(dir) ? readdir(dir; join = true) : String[])
        startswith(basename(f), "ScriptCache_") && endswith(f, ".lock") || continue
        while time() < deadline && lock_held(f)
            sleep(0.05)
        end
    end
end

function lock_held(path::String)
    Sys.iswindows() && return false
    fd = ccall(:open, Cint, (Cstring, Cint), path, 0) # O_RDONLY
    fd < 0 && return false
    try
        held = ccall(:flock, Cint, (Cint, Cint), fd, 2 | 4) != 0 # LOCK_EX | LOCK_NB
        held || ccall(:flock, Cint, (Cint, Cint), fd, 8) # LOCK_UN
        return held
    finally
        ccall(:close, Cint, (Cint,), fd)
    end
end

# Where the full output of failed subprocesses goes; the record keeps only a summary.
const LOGDIR = Ref{Union{Nothing,String}}(nothing)

function failure_message(what, out, err, timed_out, timeout; logname = nothing)
    why = timed_out ? "$what timed out after $(timeout)s" : "$what failed"
    lines = filter(!isempty, strip.(split(err, '\n')))
    msg = isempty(lines) ? why : why * ": " * join(last(lines, min(5, length(lines))), " | ")
    if LOGDIR[] !== nothing && logname !== nothing
        mkpath(LOGDIR[])
        path = joinpath(LOGDIR[], logname * ".log")
        write(path, "--- stdout ---\n" * out * "\n--- stderr ---\n" * err)
        msg *= " (full output in $(basename(path)))"
    end
    return msg
end

# Identify the build behind an arm. Read through the binary itself, so what is recorded is
# what ran.
function build_info(arm::Arm, timeout::Float64)
    code = """
    let g = Base.GIT_VERSION_INFO
        join(stdout, [string(VERSION), g.commit, g.commit_short, g.date_string, g.branch,
                      Sys.MACHINE, string(Sys.CPU_THREADS)], '\\n')
    end"""
    out, err, ok, timed_out = run_timed(`$(arm.julia) --startup-file=no -e $code`, timeout)
    ok || error("$(arm.label): " * failure_message("probing $(arm.julia)", out, err, timed_out, timeout))
    f = split(out, '\n')
    length(f) == 7 || error("$(arm.label): unexpected probe output $(repr(out))")
    return (; label = arm.label, root = arm.root, version = f[1], commit = f[2],
              commit_short = f[3], commit_date = f[4], branch = f[5], machine = f[6],
              # What this build sees, and so how many precompile workers it uses by default
              cpu_threads = parse(Int, f[7]))
end

function try_read(cmd::Cmd)
    out, _, ok, _ = run_timed(cmd, 60.0)
    return ok ? strip(out) : ""
end

function system_info()
    cpus = Sys.cpu_info()
    return (; hostname = gethostname(),
              cpu = isempty(cpus) ? "unknown" : strip(cpus[1].model),
              cpu_threads = Sys.CPU_THREADS,
              total_memory_gb = round(Sys.total_memory() / 2^30; digits = 1),
              machine = Sys.MACHINE,
              uname = try_read(`uname -sr`),
              load_avg = try_read(`uptime`),
              driver_julia = string(VERSION))
end

# The job that produced the data, for whoever fetches the artifact later.
buildkite_info() = Dict(lowercase(k[11:end]) => v for (k, v) in ENV
    if k in ("BUILDKITE_PIPELINE_SLUG", "BUILDKITE_BUILD_NUMBER", "BUILDKITE_BUILD_URL",
             "BUILDKITE_JOB_ID", "BUILDKITE_COMMIT", "BUILDKITE_BRANCH",
             "BUILDKITE_PULL_REQUEST", "BUILDKITE_PULL_REQUEST_BASE_BRANCH", "BUILDKITE_AGENT_NAME"))

# Hash of the resolved (non-stdlib) package versions, so a comparison can tell a build
# difference from a resolution difference between arms.
function packages_hash(project_dir::String)
    mf = joinpath(project_dir, "Manifest.toml")
    isfile(mf) || return nothing
    deps = get(TOML.parsefile(mf), "deps", Dict{String,Any}())
    entries = String[]
    for (name, list) in deps, e in list
        haskey(e, "git-tree-sha1") && push!(entries, name * "@" * get(e, "version", "") * "#" * e["git-tree-sha1"])
    end
    return bytes2hex(sha256(join(sort!(entries), '\n')))[1:12]
end

# Resolve and download the task's packages for one arm, without precompiling. Each arm
# gets its own copy of the project, so each resolves as a user of that build would.
function instantiate(arm::Arm, depot::String, proj::String, timeout::Float64, logname::String; setup::String = "")
    code = setup * "\nusing Pkg; Pkg.instantiate()"
    cmd = addenv(`$(arm.julia) --startup-file=no --project=$proj -e $code`,
                 arm_env(arm, depot)..., "JULIA_PKG_PRECOMPILE_AUTO" => "0")
    out, err, ok, timed_out = run_timed(cmd, timeout)
    ok || return failure_message("instantiate", out, err, timed_out, timeout; logname = logname * "-instantiate")
    return nothing
end

# Run in a copy of the task's project before it is instantiated: adds every stdlib of the
# build as a dependency and imports them all at the top of the script, before `__t1`. The
# task's packages then load into a session with many methods from outside their own
# dependencies, as when a user loads several unrelated packages. Package-image edges and
# activations are slower to restore there, and a task alone rarely shows it. The stdlibs
# are added to the project so that the extensions they trigger are precompiled with the
# rest. The imports are one statement because a toplevel loop would be compiled, and
# nothing may be compiled before the first marker.
const ADD_STDLIBS = raw"""
    using TOML
    project = Base.active_project()
    d = TOML.parsefile(project)
    deps = get!(d, "deps", Dict{String,Any}())
    names = String[]
    for name in sort!(readdir(Sys.STDLIB))
        f = joinpath(Sys.STDLIB, name, "Project.toml")
        isfile(f) || continue
        deps[name] = TOML.parsefile(f)["uuid"]
        push!(names, name)
    end
    open(io -> TOML.print(io, d), project, "w")
    script = joinpath(dirname(project), "task.jl")
    src = read(script, String)
    write(script, "import " * join(names, ", ") * "\n" * src)
    """

# The snippets mark their phases with `__t1 = time()` (before `using`), `__t2 = time()`
# (after it) and `__t3 = time()` (after the work). Write a copy of the script that also
# snapshots the GC and compile-time counters at each marker and prints the per-phase
# differences as one JSON line, so every timed run records what `@time` reports besides
# wall time: gc time and pauses, allocation, compilation and recompilation time.
# `Base.cumulative_compile_timing(true)` is what `@time` enables too.
#
# With `TTFX_GC=off` in the environment the same script disables the GC before the first
# marker and forces one full collection right after the second, so load runs without GC
# pauses and run starts from a collected heap without any; the collection's time is
# reported as `gc_after_load` and kept out of both phases by shifting `__t1` by as much
# as `__t2` moves.
#
# Nothing may be added inside a timed window. Every toplevel expression of a script is
# lowered and evaluated on its own, a fraction of a millisecond each, so a statement of
# its own between the markers is a fixed cost on every task and a 10 to 25 percent
# regression on the tasks whose run is a few milliseconds. Each addition is therefore
# part of its marker's own expression, before the clock that opens a window or after the
# one that closes it. Nothing may be compiled before `__t1` either: the first native
# compile initializes the JIT, a cost a user's `using` pays and load must keep. What
# remains is the second marker's block being lowered inside the load window, about a
# quarter of a millisecond against loads of tens of milliseconds and up.
#
# With `TTFX_INVALIDATIONS=on` (the untimed trace run) the script also logs
# invalidations from the first marker to the third and prints a summary of the load and
# run phases (ttfx_invalidations.jl). With `TTFX_TRACE=on` (the same run) it traces
# compilation over the same span, as `@trace_compile` does: every method compiled, and how
# long it took, to stderr. The summary's own compilation comes after and stays out. The
# switches are evaluated (`Core.eval`) because a toplevel expression with a `ccall` in it
# is compiled natively. Julia before 1.12 has no such switch: it notes that on stderr
# instead, and the trace file keeps the note. In
# every other run this adds a few branches not taken, before the first marker, in the
# second marker's block and after the third.
#
# With `TTFX_COUNTERS=on` (the untimed counter run) the script reads, at each marker, the
# instructions and cycles of its own thread so far (`thread_selfcounts`) and of the whole
# process (`proc_pid_rusage`), and prints the differences over the load and run phases.
# Everything julia does for a script runs on that thread: loading, inference, code
# generation and the GC, which has no threads of its own when julia runs with one. The
# process totals add what other threads did, which is mostly noise: in a short phase
# they are several times the script's own and vary from run to run (OpenBLAS's threads,
# for one, spin for a while after LinearAlgebra starts them). The reader is a function
# with a `ccall`, so it is compiled, and called once before the first marker so that
# happens there: this run's load has lost the JIT's initialization, a few milliseconds,
# which is why the timed runs do not read counters.
#
# The original `task.jl` is left alone, and a script without exactly these markers runs
# as it is.
const PHASE_MARKERS = ("__t1 = time()", "__t2 = time()", "__t3 = time()")
const STATS_PREFIX = "__TTFX_STATS__:"
const INV_PREFIX = "__TTFX_INV__:"
const UNTRACED_NOTE = "# not traced: tracing the compilation of a span needs Julia 1.12"
const COUNTERS_PREFIX = "__TTFX_CTR__:"
# `thread_selfcounts(1, ...)` fills {instructions, cycles}; words 32 and 33 of
# `proc_pid_rusage`'s are the process's (RI_INSTRUCTIONS, RI_CYCLES). False when the system
# has no such counters.
const COUNTERS_SETUP = raw"""
const __ttfx_ctr = get(ENV, "TTFX_COUNTERS", "") == "on" && Core.eval(Main, :(begin
    function __ttfx_counters()
        t = zeros(UInt64, 2); p = zeros(UInt64, 37)
        ccall(:thread_selfcounts, Cint, (Cint, Ptr{UInt64}, Csize_t), 1, t, sizeof(t)) == 0 || return nothing
        ccall(:proc_pid_rusage, Cint, (Cint, Cint, Ptr{UInt64}), getpid(), 4, p) == 0 || return nothing
        return (t[1], t[2], p[32], p[33])
    end
    try
        __ttfx_counters() isa Tuple
    catch
        false
    end
end))
"""
const COUNTERS_REPORT = """
__ttfx_ctr && let d(a, b) = "{\\"instructions\\":\$(b[1] - a[1]),\\"cycles\\":\$(b[2] - a[2])," *
                            "\\"process_instructions\\":\$(b[3] - a[3]),\\"process_cycles\\":\$(b[4] - a[4])}"
    println(stdout, "$COUNTERS_PREFIX{\\"load\\":", d(__ttfx_c1, __ttfx_c2), ",\\"run\\":", d(__ttfx_c2, __ttfx_c3), "}")
end
"""

function instrument_task(proj::String)
    script = joinpath(proj, "task.jl")
    src = read(script, String)
    all(m -> count(m, src) == 1, PHASE_MARKERS) || return script, false
    snapshot(name) = "$name = (Base.gc_num(), Base.cumulative_compile_time_ns())"
    counters(name) = "__ttfx_ctr && ($name = __ttfx_counters())"
    src = replace(src,
        PHASE_MARKERS[1] => "begin " * snapshot("__ttfx_s1") * "; " * counters("__ttfx_c1") * "; " * PHASE_MARKERS[1] * " end",
        PHASE_MARKERS[2] => """
        begin
            __ttfx_inv && (__ttfx_inv_n2 = (length(__ttfx_invlogs[1]), length(__ttfx_invlogs[2])))
            $(snapshot("__ttfx_s2"))
            __ttfx_gc_after_load = 0.0
            __ttfx_s2r = __ttfx_s2
            if __ttfx_gc_off
                __ttfx_t = time()
                GC.enable(true); GC.gc(); GC.enable(false)
                __ttfx_gc_after_load = time() - __ttfx_t
                __t1 += __ttfx_gc_after_load
                $(snapshot("__ttfx_s2r"))
            end
            $(counters("__ttfx_c2"))
            $(PHASE_MARKERS[2])
        end""",
        PHASE_MARKERS[3] => PHASE_MARKERS[3] * "\n" * counters("__ttfx_c3") * "\n" * snapshot("__ttfx_s3") * "\n" *
            "__ttfx_trace && Core.eval(Main, :(ccall(:jl_force_trace_compile_timing_disable, Cvoid, ())))")
    src = "const __ttfx_gc_off = get(ENV, \"TTFX_GC\", \"\") == \"off\"\n" *
          "const __ttfx_inv = get(ENV, \"TTFX_INVALIDATIONS\", \"\") == \"on\"\n" *
          "__ttfx_inv && include($(repr(joinpath(@__DIR__, "ttfx_invalidations.jl"))))\n" *
          "__ttfx_inv && (__ttfx_invlogs = Main.TTFXInvalidations.start())\n" *
          "const __ttfx_trace = get(ENV, \"TTFX_TRACE\", \"\") == \"on\" &&\n" *
          "    (VERSION >= v\"1.12\" || (println(stderr, \"$UNTRACED_NOTE\"); false))\n" *
          COUNTERS_SETUP *
          "Base.cumulative_compile_timing(true)\n__ttfx_gc_off && GC.enable(false)\n" *
          "__ttfx_trace && Core.eval(Main, :(ccall(:jl_force_trace_compile_timing_enable, Cvoid, ())))\n" * src * "\n" * """
    __ttfx_gc_off && GC.enable(true)
    let stats(a, b) = (d = Base.GC_Diff(b[1], a[1]);
            "{\\"gc_time\\":\$(d.total_time / 1e9),\\"gc_pauses\\":\$(d.pause),\\"gc_full\\":\$(d.full_sweep),\\"allocd\\":\$(d.allocd)," *
            "\\"compile_time\\":\$((b[2][1] - a[2][1]) / 1e9),\\"recompile_time\\":\$((b[2][2] - a[2][2]) / 1e9)}")
        println(stdout, "$STATS_PREFIX{\\"gc_off\\":\$__ttfx_gc_off,\\"gc_after_load\\":\$__ttfx_gc_after_load,\\"t1\\":\$__t1,\\"load\\":",
                stats(__ttfx_s1, __ttfx_s2), ",\\"run\\":", stats(__ttfx_s2r, __ttfx_s3), "}")
    end
    __ttfx_inv && Main.TTFXInvalidations.stop()
    __ttfx_inv && Main.TTFXInvalidations.report(__ttfx_invlogs, __ttfx_inv_n2)
    """ * COUNTERS_REPORT
    instrumented = joinpath(proj, "task_ttfx.jl")
    write(instrumented, src)
    return instrumented, true
end

# The task script once more, after the timed runs so it warms nothing they measure,
# tracing compilation and logging invalidations from its first marker to its third
# (instrument_task): every method compiled, and how long it took, goes to `tracefile`.
# Returns the trace's summary and the invalidations summary ttfx_invalidations.jl prints,
# or nothing for the latter when the run failed. A script without the markers is traced
# as a whole process (--trace-compile --trace-compile-timing) and logs no invalidations.
# A failed or untraced run is noted in the trace (`ok` false) and does not touch the record.
const TRACE_LINE = r"^(#=.*=# )?precompile\("

function trace_run(arm::Arm, env, proj::String, script::String, timeout::Float64, tracefile::String, logname::String)
    mkpath(dirname(tracefile))
    rm(tracefile; force = true)
    instrumented = script != joinpath(proj, "task.jl")
    cmd = instrumented ?
        addenv(`$(arm.julia) --startup-file=no --color=no --project=$proj $script`, env...,
               "TTFX_TRACE" => "on", "TTFX_INVALIDATIONS" => "on") :
        addenv(`$(arm.julia) --startup-file=no --project=$proj --trace-compile=$tracefile --trace-compile-timing $script`, env...)
    out, err, ok, timed_out = run_timed(cmd, timeout)
    traced = true
    instrumented && open(tracefile, "w") do io
        for l in eachline(IOBuffer(err))
            l == UNTRACED_NOTE && (traced = false)
            (l == UNTRACED_NOTE || occursin(TRACE_LINE, l)) && println(io, l)
        end
    end
    ok || open(io -> println(io, "# ", failure_message("trace run", out, err, timed_out, timeout; logname = logname * "-trace")), tracefile, "a")
    statements = isfile(tracefile) ? count(l -> occursin(TRACE_LINE, l), eachline(tracefile)) : 0
    m = match(Regex("^" * INV_PREFIX * raw"(\{.*\})$", "m"), out)
    inv = ok && instrumented && m !== nothing ? json_parse(m.captures[1]) : nothing
    return (; file = tracefile, statements, ok = ok && traced), inv
end

# The task script once more, cold and untimed, reading the instructions and cycles of its
# load and run phases (instrument_task). Returns them, each as {instructions, cycles,
# process_instructions, process_cycles}, or the failure message.
function counter_run(task_cmd::Cmd, timeout::Float64, logname::String)
    out, err, ok, timed_out = run_timed(addenv(task_cmd, "TTFX_COUNTERS" => "on"), timeout)
    ok || return failure_message("counter run", out, err, timed_out, timeout; logname)
    m = match(Regex("^" * COUNTERS_PREFIX * raw"(\{.*\})$", "m"), out)
    m === nothing && return "the counter run printed no counters"
    c = json_parse(m.captures[1])
    return (; load = c["load"], run = c["run"])
end

# The first process to load freshly written pkgimages pays a one-time cost that no later
# process does, the GC-off set's first included: on the macOS agents some 55 to 110 ms a
# task, up to 670 ms, that a user pays once after precompiling rather than on every
# `using`. One untimed process that loads every direct dependency of the project takes
# it, so the cold load of both sets of repeats is a load from cold caches and nothing
# more. A dependency that fails to load here fails in the timed runs, which report it.
function warmup_load(arm::Arm, env, proj::String, timeout::Float64)
    code = """
        using TOML
        for (name, uuid) in get(TOML.parsefile(Base.active_project()), "deps", Dict())
            try
                Base.require(Base.PkgId(Base.UUID(uuid), name))
            catch
            end
        end
        """
    run_timed(addenv(`$(arm.julia) --startup-file=no --project=$proj -e $code`, env...,
                     "JULIA_PKG_PRECOMPILE_AUTO" => "0"), timeout)
    return nothing
end

# One sample: clear the caches, precompile the project, load its packages once untimed
# (warmup_load), then run the task script `repeats` times in fresh processes. With
# `precompile = false` the depot already holds this arm's package images, and they are
# used as they are. With --counters the script then runs once more, cold and untimed,
# for the instructions and cycles of its phases (counter_run). With `tracefile`, the
# script runs once more after
# them, untimed, traced and logging invalidations (trace_run). With `stdlibs`, a project and
# script, the task first runs once in that copy of its project (stdlibs_run).
function measure(arm::Arm, depot::String, proj::String, script::String, repeats::Int, timeout::Float64, logname::String;
                 tracefile::Union{Nothing,String} = nothing, stdlibs = nothing, precompile::Bool = true)
    precompile && clear_compiled!(depot)
    env = arm_env(arm, depot)
    pc = precompile ? precompile_project(arm, env, proj, timeout, logname) : nothing
    pc isa String && return (; status = "error", error = pc)
    warmup_load(arm, env, proj, timeout)
    clear_objcache!(depot)

    task_cmd = addenv(`$(arm.julia) --startup-file=no --project=$proj $script`, env...)
    r = run_repeats(task_cmd, repeats, timeout, logname * "-task")
    status = length(r.load) == repeats ? "ok" : isempty(r.load) ? "error" : "partial"
    # The GC-off repeats only exist for an instrumented script (the env var does nothing
    # to a plain task.jl), and are skipped once the normal ones failed. The object cache
    # the normal repeats filled goes first, so their first repeat is as cold as the
    # normal first repeat was (warmup_load took the one cost that clearing it does not
    # bring back from both).
    g = nothing
    if script != joinpath(proj, "task.jl") && status != "error"
        clear_objcache!(depot)
        g = run_repeats(addenv(task_cmd, "TTFX_GC" => "off"), repeats, timeout, logname * "-gcoff")
    end
    # As cold as the first repeat of either set, so the object cache goes again
    c = nothing
    if COUNTERS[] && script != joinpath(proj, "task.jl") && status != "error"
        clear_objcache!(depot)
        c = counter_run(task_cmd, timeout, logname * "-counters")
    end
    # Before the trace run, which would warm what this measures. Its packages are mostly
    # precompiled by now, in the same depot.
    s = stdlibs === nothing || status == "error" ? nothing : stdlibs_run(arm, depot, env, stdlibs..., timeout, logname; precompile)
    trace, inv = tracefile === nothing || isempty(r.load) ? (nothing, nothing) :
        trace_run(arm, env, proj, script, timeout, tracefile, logname)
    return (; status, error = status == "ok" ? nothing : r.err,
              precompile_time = pc === nothing ? nothing : pc.time,
              precompile_counters = pc === nothing ? nothing : pc.counters,
              precompile_counters_stdlibs = s isa NamedTuple ? s.precompile_counters : nothing,
              load_counters = c isa NamedTuple ? c.load : nothing,
              run_counters = c isa NamedTuple ? c.run : nothing,
              error_counters = c isa String ? c : nothing,
              load_times = r.load, run_times = r.run, total_times = r.total, preload_times = r.preload,
              load_stats = r.load_stats, run_stats = r.run_stats,
              load_times_gcoff = g === nothing ? Float64[] : g.load,
              run_times_gcoff = g === nothing ? Float64[] : g.run,
              total_times_gcoff = g === nothing ? Float64[] : g.total,
              load_stats_gcoff = g === nothing ? Any[] : g.load_stats,
              run_stats_gcoff = g === nothing ? Any[] : g.run_stats,
              gc_after_load = g === nothing ? Float64[] : g.gc_after_load,
              error_gcoff = g === nothing || length(g.load) == repeats ? nothing : g.err,
              precompile_time_stdlibs = s isa NamedTuple ? s.precompile_time : nothing,
              load_times_stdlibs = s isa NamedTuple ? s.load : Float64[],
              run_times_stdlibs = s isa NamedTuple ? s.run : Float64[],
              total_times_stdlibs = s isa NamedTuple ? s.total : Float64[],
              load_stats_stdlibs = s isa NamedTuple ? s.load_stats : Any[],
              run_stats_stdlibs = s isa NamedTuple ? s.run_stats : Any[],
              error_stdlibs = s isa String ? s : s isa NamedTuple && isempty(s.load) ? s.err : nothing,
              trace, invalidations = inv)
end

# `Pkg.precompile()` of the project: its time, and with --counters the instructions and
# cycles of the whole process tree, which also has the process's startup and its loading
# of Pkg; or the failure message.
function precompile_project(arm::Arm, env, proj::String, timeout::Float64, logname::String)
    code = "using Pkg; t = @elapsed Pkg.precompile(); print(\"__TTFX_T__:\", t)"
    tree = COUNTERS[] ? TreeCounters() : nothing
    out, err, ok, timed_out = run_timed(
        addenv(`$(arm.julia) --startup-file=no --project=$proj -e $code`,
               env..., "JULIA_PKG_PRECOMPILE_AUTO" => "0"), timeout; tree)
    ok || return failure_message("precompile", out, err, timed_out, timeout; logname = logname * "-precompile")
    pm = match(r"__TTFX_T__:([\d.eE+-]+)", out)
    pm === nothing && return "could not parse precompile time from $(repr(out))"
    return (; time = parse(Float64, pm.captures[1]), counters = tree === nothing ? nothing : totals(tree))
end

# The task once, cold, in the stdlibs copy of its project (ADD_STDLIBS), after an untimed
# precompile and warmup load of that copy. Only the cold load is compared, so one run.
# Returns the precompile time and the run's numbers, or the failure message.
function stdlibs_run(arm::Arm, depot::String, env, proj::String, script::String, timeout::Float64, logname::String;
                     precompile::Bool = true)
    t = precompile ? precompile_project(arm, env, proj, timeout, logname * "-stdlibs") : nothing
    t isa String && return t
    warmup_load(arm, env, proj, timeout)
    clear_objcache!(depot)
    r = run_repeats(addenv(`$(arm.julia) --startup-file=no --project=$proj $script`, env...), 1, timeout, logname * "-stdlibs")
    return (; precompile_time = t === nothing ? nothing : t.time,
              precompile_counters = t === nothing ? nothing : t.counters, r...)
end

# The task script `repeats` times in fresh processes, stopping at the first failure. An
# instrumented script also reports when its first marker ran, which gives the time from
# spawning the process to it (`preload`). The two processes share the wall clock. In a GC-off
# run the reported marker was moved later by the collection after load, so that is taken off.
function run_repeats(task_cmd::Cmd, repeats::Int, timeout::Float64, logname::String)
    load, run, total, gc_after_load, preload = Float64[], Float64[], Float64[], Float64[], Float64[]
    load_stats, run_stats = Any[], Any[]
    err_msg = ""
    for _ in 1:repeats
        t0 = time()
        out, err, ok, timed_out = run_timed(task_cmd, timeout)
        m = match(r"([\d.eE+-]+),\s*([\d.eE+-]+),\s*([\d.eE+-]+)\s+seconds", out)
        if m === nothing || !ok
            err_msg = failure_message("task", out, err, timed_out, timeout; logname = logname * "$(length(load) + 1)")
            break
        end
        lt, rt, tt = parse.(Float64, m.captures)
        push!(load, lt); push!(run, rt); push!(total, tt)
        sm = match(Regex("^" * STATS_PREFIX * raw"(\{.*\})$", "m"), out)
        if sm !== nothing
            st = json_parse(sm.captures[1])
            push!(load_stats, st["load"]); push!(run_stats, st["run"])
            push!(gc_after_load, Float64(st["gc_after_load"]))
            haskey(st, "t1") && push!(preload, Float64(st["t1"]) - Float64(st["gc_after_load"]) - t0)
        end
    end
    return (; load, run, total, load_stats, run_stats, gc_after_load, preload, err = err_msg)
end

median(x) = (s = sort(x); n = length(s); isodd(n) ? s[(n + 1) ÷ 2] : (s[n ÷ 2] + s[n ÷ 2 + 1]) / 2)

# The time from spawning an interactive julia on a pseudo-terminal to its first `julia> `
# prompt; then it is sent `exit()`, which is not timed. Returns the time, with the
# process's instructions and cycles up to then (--counters; read from outside as soon as
# the prompt is seen, so they cost the measured process nothing), or the failure message
# with the output so far.
function repl_startup(arm::Arm, env, timeout::Float64)
    fdm, fds = Ref{Cint}(), Ref{Cint}()
    ccall(:openpty, Cint, (Ptr{Cint}, Ptr{Cint}, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}),
          fdm, fds, C_NULL, C_NULL, C_NULL) == 0 || return "openpty failed: " * Libc.strerror()
    pty = Base.TTY(RawFD(fdm[]))
    cmd = addenv(`$(arm.julia) --startup-file=no --history-file=no --color=no --banner=no`, env..., "TERM" => "xterm")
    seen = ""
    counters = nothing
    rusage = zeros(UInt64, RI_WORDS)
    t0 = time()
    proc = run(cmd, RawFD(fds[]), RawFD(fds[]), RawFD(fds[]); wait = false)
    ccall(:close, Cint, (Cint,), fds[])
    # Closing the terminal ends the read below when julia never prompts
    timer = Timer(_ -> (process_running(proc) && kill(proc); close(pty)), timeout)
    t = nothing
    try
        while !eof(pty)
            seen *= String(readavailable(pty))
            if occursin("julia> ", seen)
                t = time() - t0
                COUNTERS[] && (counters = process_counters!(rusage, getpid(proc)))
                break
            end
        end
        if t !== nothing
            write(pty, "exit()\r")
            # Julia waits for its output to be read before it exits
            while !eof(pty)
                readavailable(pty)
            end
        end
    catch e
        e isa Base.IOError || rethrow()
    finally
        close(timer)
        process_running(proc) && kill(proc)
        wait(proc)
        close(pty)
    end
    t !== nothing && success(proc) && return (; time = t, counters)
    why = t === nothing ? "no prompt within $(timeout)s" : "exit() failed"
    return "REPL startup: $why; output: $(repr(seen))"
end

# The instructions and cycles of one `julia -e ''`, from its start to its exit, or nothing.
# They are the whole process's, which only the kernel still has once it has exited:
# `/usr/bin/time -l` reads them as it reaps the process and prints them. It is a run of
# its own because the timed ones must not have another process started around them.
const TIME_COUNTERS = (r"(\d+)\s+instructions retired", r"(\d+)\s+cycles elapsed")
function startup_counters(arm::Arm, env, timeout::Float64)
    err = try
        run_timed(addenv(`/usr/bin/time -l $(arm.julia) --startup-file=no -e ''`, env...), timeout)[2]
    catch
        return nothing
    end
    m = map(re -> match(re, err), TIME_COUNTERS)
    any(isnothing, m) && return nothing
    return (; instructions = parse(Int, m[1].captures[1]), cycles = parse(Int, m[2].captures[1]))
end

# `julia -e ''`, and the REPL to its first prompt, in fresh processes, `runs` times each per
# arm and block. The arms alternate from run to run, so drift lands on both alike. Each
# arm's first run in a block is not timed: it pages the build in from disk, which a user
# pays once and not on every start. With --counters each timed `-e ''` run is followed by
# an untimed one that reads the process's instructions and cycles (startup_counters).
function measure_startup(arms::Vector{Arm}, depot::String, runs::Int, blocks::Int, timeout::Float64)
    records = Any[]
    for block in 1:blocks
        order = isodd(block) ? arms : reverse(arms)
        times = Dict(arm.label => Float64[] for arm in arms)
        repl_times = Dict(arm.label => Float64[] for arm in arms)
        # Per arm: -e '' instructions and cycles, then the REPL's
        counts = Dict(arm.label => (Int[], Int[], Int[], Int[]) for arm in arms)
        count!(arm, k, c) = c === nothing || (push!(counts[arm.label][k], Int(c.instructions)); push!(counts[arm.label][k + 1], Int(c.cycles)))
        errs = Dict{String,String}()
        repl_errs = Dict{String,String}()
        for i in 0:runs, arm in (isodd(i) ? reverse(order) : order)
            env = arm_env(arm, depot)
            if !haskey(errs, arm.label)
                t0 = time()
                out, err, ok, timed_out = run_timed(addenv(`$(arm.julia) --startup-file=no -e ''`, env...), timeout)
                t = time() - t0
                if !ok
                    errs[arm.label] = failure_message("startup", out, err, timed_out, timeout; logname = "startup-$(arm.label)-b$block")
                elseif i > 0
                    push!(times[arm.label], t)
                    COUNTERS[] && count!(arm, 1, startup_counters(arm, env, timeout))
                end
            end
            if !haskey(repl_errs, arm.label)
                t = repl_startup(arm, env, timeout)
                if t isa String
                    repl_errs[arm.label] = t
                elseif i > 0
                    push!(repl_times[arm.label], t.time)
                    count!(arm, 3, t.counters)
                end
            end
        end
        for (pos, arm) in enumerate(order)
            push!(records, (; arm = arm.label, package = "julia", task = "startup", block, order = pos,
                              status = haskey(errs, arm.label) ? "error" : "ok", error = get(errs, arm.label, nothing),
                              packages_hash = nothing, startup_times = times[arm.label],
                              startup_repl_times = repl_times[arm.label], error_repl = get(repl_errs, arm.label, nothing),
                              startup_instructions = counts[arm.label][1], startup_cycles = counts[arm.label][2],
                              startup_repl_instructions = counts[arm.label][3], startup_repl_cycles = counts[arm.label][4]))
            summary(t) = @sprintf("median %d ms, min %d ms", round(Int, 1000median(t)), round(Int, 1000minimum(t)))
            instr(v) = isempty(v) ? "" : @sprintf(", median %.1f M instructions", median(v) / 1e6)
            println("  ", lpad(block, 3), "  ", rpad(arm.label, 8), "  -e '': ",
                    haskey(errs, arm.label) ? "\e[31mFAILED\e[0m: $(errs[arm.label])" : summary(times[arm.label]) * instr(counts[arm.label][1]),
                    " · to the REPL prompt: ",
                    haskey(repl_errs, arm.label) ? "\e[31mFAILED\e[0m: $(repl_errs[arm.label])" : summary(repl_times[arm.label]) * instr(counts[arm.label][3]),
                    " · $runs runs each")
        end
        flush(stdout)
    end
    return records
end

# The log shows one row per sample under a header printed once per task. Columns are
# (group, name, width, value of a record); a group's label sits above its columns.
ms(x) = x === nothing ? "–" : string(round(Int, 1000x))
secs(x) = x === nothing ? "–" : @sprintf("%.2fs", x)
cold(v) = isempty(v) ? nothing : v[1]
cold(v, key) = isempty(v) ? nothing : v[1][key]

mega(x) = x === nothing ? "–" : string(round(Int, x / 1e6))
instructions(::Nothing) = nothing
instructions(c::NamedTuple) = c.instructions
instructions(c::AbstractDict) = c["instructions"]

function log_columns(armwidth::Int, instrumented::Bool, stdlibs::Bool)
    cols = Any[("", "blk", 3, r -> string(r.block)), ("", "arm", armwidth, r -> r.arm),
               ("", "precomp", 8, r -> secs(r.precompile_time)),
               ("cold (ms)", "load", 5, r -> ms(cold(r.load_times))),
               ("cold (ms)", "run", 5, r -> ms(cold(r.run_times)))]
    instrumented && insert!(cols, 4, ("cold (ms)", "start", 5, r -> ms(cold(r.preload_times))))
    if instrumented
        append!(cols, [("GC off (ms)", "load", 5, r -> ms(cold(r.load_times_gcoff))),
                       ("GC off (ms)", "run", 5, r -> ms(cold(r.run_times_gcoff))),
                       ("GC off (ms)", "gc", 4, r -> ms(cold(r.gc_after_load)))])
    end
    if stdlibs
        append!(cols, [("stdlibs first (ms)", "load", 5, r -> ms(cold(r.load_times_stdlibs))),
                       ("stdlibs first (ms)", "run", 5, r -> ms(cold(r.run_times_stdlibs))),
                       ("stdlibs first (ms)", "precomp", 8, r -> secs(r.precompile_time_stdlibs))])
    end
    if instrumented
        append!(cols, [("compile (ms)", "load", 5, r -> ms(cold(r.load_stats, "compile_time"))),
                       ("compile (ms)", "run", 5, r -> ms(cold(r.run_stats, "compile_time"))),
                       ("compile (ms)", "recomp", 6, r -> ms(cold(r.run_stats, "recompile_time"))),
                       ("gc (ms)", "load", 5, r -> ms(cold(r.load_stats, "gc_time"))),
                       ("gc (ms)", "run", 5, r -> ms(cold(r.run_stats, "gc_time")))])
    end
    if COUNTERS[]
        push!(cols, ("instructions (M)", "precomp", 7, r -> mega(instructions(r.precompile_counters))))
        instrumented && append!(cols, [("instructions (M)", "load", 6, r -> mega(instructions(r.load_counters))),
                                       ("instructions (M)", "run", 6, r -> mega(instructions(r.run_counters)))])
    end
    # Widen a group's last column when its label is longer than its columns.
    for g in unique(first.(cols))
        idx = findall(c -> c[1] == g, cols)
        w = sum(cols[i][3] for i in idx) + 2 * (length(idx) - 1)
        if length(g) > w
            c = cols[idx[end]]
            cols[idx[end]] = (c[1], c[2], c[3] + length(g) - w, c[4])
        end
    end
    return cols
end

# One line from per-column cells, two spaces apart within a group and a bar between groups.
function log_line(cols, cells)
    io = IOBuffer()
    print(io, "  ")
    for (i, (c, cell)) in enumerate(zip(cols, cells))
        i > 1 && print(io, c[1] == cols[i - 1][1] ? "  " : " │ ")
        print(io, c[2] == "arm" ? rpad(cell, c[3]) : lpad(cell, c[3]))
    end
    return String(take!(io))
end

function log_header(cols)
    # Each group's label is left-aligned over its first column.
    labels = String[]
    i = 1
    while i <= length(cols)
        j = i
        while j < length(cols) && cols[j + 1][1] == cols[i][1]
            j += 1
        end
        w = sum(cols[k][3] for k in i:j) + 2 * (j - i)
        push!(labels, rpad(cols[i][1], w))
        i = j + 1
    end
    top = "  " * join(labels, " │ ")
    return rstrip(top), log_line(cols, [c[2] == "arm" ? "arm" : c[2] for c in cols])
end

log_row(cols, rec) = log_line(cols, [c[4](rec) for c in cols])

function main()
    opts, arms = parse_args(ARGS)
    blocks = parse(Int, opts["blocks"])
    repeats = parse(Int, opts["repeats"])
    timeout = parse(Float64, opts["timeout"])
    startup_runs = parse(Int, opts["startup"])
    precompile_once = opts["precompile-once"]
    depot = something(opts["depot"], mktempdir(; prefix = "ttfx-depot-"))
    workdir = something(opts["workdir"], mktempdir(; prefix = "ttfx-work-"))
    mkpath(depot); mkpath(workdir)
    LOGDIR[] = opts["logdir"]
    tracedir = opts["tracedir"]
    COUNTERS[] = opts["counters"] && counters_available()
    opts["counters"] && !COUNTERS[] && println("NOTE: this system has no instruction and cycle counters to read; --counters does nothing")

    all_tasks = find_tasks(abspath(opts["tasks"]))
    tasks, stale = select_tasks(all_tasks, opts["exclude"])
    for n in stale
        println("NOTE: excluded task $n is not in the snippets checkout")
    end
    isempty(tasks) && error("no tasks to run")

    builds = Dict(arm.label => build_info(arm, timeout) for arm in arms)
    meta = (; timestamp = string(Dates.now(Dates.UTC)) * "Z",
              arms = builds,
              arm_order = [arm.label for arm in arms],
              system = system_info(),
              settings = (; blocks, repeats, startup_runs, timeout_s = timeout, depot, stdlibs = opts["stdlibs"], precompile_once, counters = COUNTERS[], n_tasks = length(tasks),
                            tasks = [t.package * "/" * t.task for t in tasks],
                            excluded = filter(∉(stale), opts["exclude"] === nothing ? String[] :
                                              [strip(first(split(l, '#'))) for l in eachline(opts["exclude"])])),
              snippets = (; commit = opts["snippets-commit"]),
              buildkite = buildkite_info())
    write(opts["meta"], json_write(meta) * "\n")

    sys = meta.system
    println("Machine: $(sys.hostname)  $(sys.cpu)  $(sys.cpu_threads) threads  $(sys.total_memory_gb) GiB  $(sys.uname)")
    for arm in arms
        b = builds[arm.label]
        println("  $(rpad(arm.label, 8)) $(b.version)  $(b.commit_short)  $(b.commit_date)  sees $(b.cpu_threads) CPU threads")
    end
    println("$(length(tasks)) tasks, $blocks blocks (ABBA), $repeats repeats, timeout $(timeout)s",
            precompile_once ? ", precompiled in block 1 only" : "")
    println("Load at start: $(sys.load_avg)")
    flush(stdout)

    park!(arms)
    if startup_runs > 0
        println("--- julia startup (julia -e '')")
        write(opts["startup-results"], json_write(measure_startup(arms, depot, startup_runs, blocks, timeout)) * "\n")
    end

    stashdir = joinpath(workdir, "compiled")
    records = Any[]
    write_results() = write(opts["results"], json_write(records) * "\n")

    for (ti, task) in enumerate(tasks)
        label = task.package * "/" * task.task
        println("--- $label")
        flush(stdout)
        rm(stashdir; recursive = true, force = true)
        projs = Dict{String,String}()
        scripts = Dict{String,String}()
        failed = Dict{String,String}()
        stdlibs = Dict{String,Any}()  # per arm: (project, script), or why there is none
        instrumented_task = false
        summaries = Pair{String,String}[]  # per arm, the trace and invalidations of block 1
        for arm in arms
            proj = joinpath(workdir, "tasks", arm.label, task.package, task.task)
            rm(proj; recursive = true, force = true)
            mkpath(dirname(proj))
            cp(task.dir, proj)
            projs[arm.label] = proj
            msg = instantiate(arm, depot, proj, timeout, "$(task.package)-$(task.task)-$(arm.label)")
            msg === nothing || (failed[arm.label] = "instantiate: " * msg)
            scripts[arm.label], instrumented = instrument_task(proj)
            instrumented_task |= instrumented
            instrumented || arm !== first(arms) ||
                println("  note: task.jl does not use the standard phase markers, so no per-phase gc/compile stats")
            if opts["stdlibs"]
                sproj = joinpath(workdir, "tasks-stdlibs", arm.label, task.package, task.task)
                rm(sproj; recursive = true, force = true)
                mkpath(dirname(sproj))
                cp(task.dir, sproj)
                msg = instantiate(arm, depot, sproj, timeout, "$(task.package)-$(task.task)-$(arm.label)-stdlibs"; setup = ADD_STDLIBS)
                stdlibs[arm.label] = msg === nothing ? (sproj, first(instrument_task(sproj))) : "instantiate: " * msg
            end
        end
        cols = log_columns(maximum(a -> length(a.label), arms), instrumented_task, opts["stdlibs"])
        foreach(println, log_header(cols))
        stop = false
        again = false
        for block in 1:blocks
            stop && break
            if precompile_once && block == 2
                times = [r.precompile_time for r in records if r.package == task.package && r.task == task.task && r.block == 1]
                again = length(times) == length(arms) && precompile_differs(times)
                again && println("  precompile differs by ", @sprintf("%.1f%%", 100 * (maximum(times) / minimum(times) - 1)),
                                 " in block 1; precompiling again in the later blocks")
            end
            order = isodd(precompile_once ? block + ti - 1 : block) ? arms : reverse(arms)
            for (pos, arm) in enumerate(order)
                result = if haskey(failed, arm.label)
                    (; status = "error", error = failed[arm.label])
                else
                    try
                        sl = get(stdlibs, arm.label, nothing)
                        stash = joinpath(stashdir, arm.label)
                        reuse = precompile_once && block > 1 && !again
                        reuse && restore_compiled!(depot, stash)
                        res = measure(arm, depot, projs[arm.label], scripts[arm.label], repeats, timeout, "$(task.package)-$(task.task)-$(arm.label)-b$block";
                                      tracefile = tracedir === nothing || block != 1 ? nothing :
                                          joinpath(tracedir, "$(task.package)-$(task.task)-$(arm.label).log"),
                                      stdlibs = sl isa Tuple ? sl : nothing, precompile = !reuse)
                        precompile_once && block < blocks && stash_compiled!(depot, stash)
                        sl isa String ? merge(res, (; error_stdlibs = sl)) : res
                    catch e
                        (; status = "error", error = sprint(showerror, e))
                    end
                end
                rec = (; arm = arm.label, package = task.package, task = task.task, block, order = pos,
                         status = result.status, error = get(result, :error, nothing),
                         precompile_time = get(result, :precompile_time, nothing),
                         load_times = get(result, :load_times, Float64[]),
                         run_times = get(result, :run_times, Float64[]),
                         total_times = get(result, :total_times, Float64[]),
                         load_stats = get(result, :load_stats, Any[]),
                         run_stats = get(result, :run_stats, Any[]),
                         load_times_gcoff = get(result, :load_times_gcoff, Float64[]),
                         run_times_gcoff = get(result, :run_times_gcoff, Float64[]),
                         total_times_gcoff = get(result, :total_times_gcoff, Float64[]),
                         load_stats_gcoff = get(result, :load_stats_gcoff, Any[]),
                         run_stats_gcoff = get(result, :run_stats_gcoff, Any[]),
                         gc_after_load = get(result, :gc_after_load, Float64[]),
                         error_gcoff = get(result, :error_gcoff, nothing),
                         invalidations = get(result, :invalidations, nothing),
                         packages_hash = packages_hash(projs[arm.label]),
                         precompile_time_stdlibs = get(result, :precompile_time_stdlibs, nothing),
                         load_times_stdlibs = get(result, :load_times_stdlibs, Float64[]),
                         run_times_stdlibs = get(result, :run_times_stdlibs, Float64[]),
                         total_times_stdlibs = get(result, :total_times_stdlibs, Float64[]),
                         load_stats_stdlibs = get(result, :load_stats_stdlibs, Any[]),
                         run_stats_stdlibs = get(result, :run_stats_stdlibs, Any[]),
                         error_stdlibs = get(result, :error_stdlibs, nothing),
                         preload_times = get(result, :preload_times, Float64[]),
                         precompile_counters = get(result, :precompile_counters, nothing),
                         precompile_counters_stdlibs = get(result, :precompile_counters_stdlibs, nothing),
                         load_counters = get(result, :load_counters, nothing),
                         run_counters = get(result, :run_counters, nothing),
                         error_counters = get(result, :error_counters, nothing))
                push!(records, rec)
                write_results()
                if rec.status == "ok"
                    println(log_row(cols, rec))
                    rec.error_gcoff === nothing || println("      GC-off runs failed: $(rec.error_gcoff)")
                    rec.error_stdlibs === nothing || println("      stdlibs-first run failed: $(rec.error_stdlibs)")
                    rec.error_counters === nothing || println("      counter run failed: $(rec.error_counters)")
                else
                    # Red, and `^^^ +++` makes Buildkite expand this task's log group
                    println("  ", lpad(block, 3), "  ", rpad(arm.label, cols[2][3]), "  \e[31mFAILED\e[0m ($(rec.status)): $(rec.error)")
                    println("^^^ +++")
                    stop = true
                end
                trace = get(result, :trace, nothing)
                inv = get(result, :invalidations, nothing)
                if trace !== nothing || inv !== nothing
                    parts = String[]
                    trace === nothing || push!(parts, "trace $(trace.statements) statements" * (trace.ok ? "" : " (see the note in $(basename(trace.file)))"))
                    inv === nothing || push!(parts, @sprintf("invalidated on load %d (%d by definitions, %d rejected), on run %d",
                        inv["load"]["invalidated"], inv["load"]["by_definition"], inv["load"]["rejected_at_load"], inv["run"]["invalidated"]))
                    push!(summaries, arm.label => join(parts, " · "))
                end
                flush(stdout)
            end
            stop && block < blocks && println("  skipping the remaining blocks of $label")
        end
        for (a, line) in summaries
            println("  ", rpad(a * ":", cols[2][3] + 1), " ", line)
        end
    end
    println("--- Done: $(length(records)) records in $(opts["results"])")
end

main()
