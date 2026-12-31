# What the explorer does to files, each as a record its undo reverses. An undo
# performs the reverse and returns it as an operation of its own, which is what
# redo then undoes: one function, `undo`, serves both directions.
#
#   Trashed  → undo: restore      → Restored → undo: trash again
#   Moved    → undo: move back    → Moved (reversed)
#   Copied   → undo: trash copies → Trashed
#   Created  → undo: trash it     → Trashed
#
# A permanent delete is not recorded: nothing can undo it.

abstract type Operation end

struct Trashed <: Operation
    items::Vector{TrashedItem}
end
struct Restored <: Operation
    paths::Vector{String}
end
struct Moved <: Operation
    moves::Vector{Pair{String,String}}     # from => to
end
struct Copied <: Operation
    paths::Vector{String}                  # the copies
end
struct Created <: Operation
    paths::Vector{String}                  # new folders, uploads
end

Base.isempty(op::Trashed) = isempty(op.items)
Base.isempty(op::Restored) = isempty(op.paths)
Base.isempty(op::Moved) = isempty(op.moves)
Base.isempty(op::Copied) = isempty(op.paths)
Base.isempty(op::Created) = isempty(op.paths)

count_label(n) = n == 1 ? "1 item" : "$n items"
label(op::Trashed) = "delete " * count_label(length(op.items))
label(op::Restored) = "restore " * count_label(length(op.paths))
label(op::Moved) = length(op.moves) == 1 && dirname(op.moves[1][1]) == dirname(op.moves[1][2]) ?
    "rename" : "move " * count_label(length(op.moves))
label(op::Copied) = "copy " * count_label(length(op.paths))
label(op::Created) = length(op.paths) == 1 ? "new " * basename(op.paths[1]) : "create " * count_label(length(op.paths))

undo(op::Trashed, ::Trash) = Restored([restore!(item) for item in reverse(op.items)])
undo(op::Restored, t::Trash) = Trashed([trash!(t, p) for p in op.paths])
function undo(op::Moved, ::Trash)
    back = Pair{String,String}[]
    for (from, to) in reverse(op.moves)
        (ispath(from) || islink(from)) && error("can't move $to back: $from exists again")
        mv(to, from)          # a rename, or a copy and delete across filesystems
        push!(back, to => from)
    end
    return Moved(back)
end
undo(op::Copied, t::Trash) = Trashed([trash!(t, p) for p in op.paths if ispath(p) || islink(p)])
undo(op::Created, t::Trash) = Trashed([trash!(t, p) for p in op.paths if ispath(p) || islink(p)])

"""
    History(trash)

The undo and redo stacks of everything done through explorers that share it.
"""
struct History
    trash::Trash
    done::Vector{Operation}
    # What undoing left: the reverse operation, and the label of what it undid
    # ("Redo delete 3 items", not the restore that undoing was).
    undone::Vector{Pair{Operation,String}}
    lock::ReentrantLock
end
History(trash::Trash) = History(trash, Operation[], Pair{Operation,String}[], ReentrantLock())

function Base.push!(h::History, op::Operation)
    @lock h.lock begin
        push!(h.done, op)
        empty!(h.undone)
    end
    return op
end

# Undo the last operation; the reverse goes on the redo stack. An undo that
# fails leaves the operation where it was, so it can be tried again. Returns
# the undone operation.
function undo!(h::History)
    @lock h.lock begin
        isempty(h.done) && return nothing
        op = h.done[end]
        reverse = undo(op, h.trash)
        pop!(h.done)
        push!(h.undone, reverse => label(op))
        return op
    end
end

# Do again what the last undo undid. Returns it, as done this time.
function redo!(h::History)
    @lock h.lock begin
        isempty(h.undone) && return nothing
        again = undo(first(h.undone[end]), h.trash)
        pop!(h.undone)
        push!(h.done, again)
        return again
    end
end

undo_label(h::History) = @lock h.lock isempty(h.done) ? nothing : label(h.done[end])
redo_label(h::History) = @lock h.lock isempty(h.undone) ? nothing : last(h.undone[end])

# ── Names ────────────────────────────────────────────────────────────────────

# Windows' names: a copy into the same folder is "a - Copy.txt", then
# "a - Copy (2).txt"; keeping both of two same-named files is "a (2).txt".
function free_name(dir::String, name::String; copy::Bool = false)
    base, ext = isdir(joinpath(dir, name)) ? (name, "") : splitext(name)
    taken(n) = ispath(joinpath(dir, n)) || islink(joinpath(dir, n))
    stem = copy ? base * " - Copy" : base
    candidate = copy ? stem * ext : name
    i = 1
    while taken(candidate)
        i += 1
        candidate = string(stem, " (", i, ")", ext)
    end
    return candidate
end

"A name a person may give a file: not empty, no '/', not '.' or '..', and what else Windows forbids there."
function check_name(name::AbstractString)
    isempty(strip(name)) && throw(ArgumentError("a name can't be empty"))
    for c in (Sys.iswindows() ? "\\/:*?\"<>|" : "/")
        c in name && throw(ArgumentError("a name can't contain '$c'"))
    end
    any(Sys.iswindows() ? iscntrl : ==('\0'), name) && throw(ArgumentError("a name can't contain control characters"))
    name in (".", "..") && throw(ArgumentError("a name can't be '$name'"))
    if Sys.iswindows()
        endswith(name, r"[. ]") && throw(ArgumentError("a name can't end with a dot or a space on Windows"))
        # Devices, whatever comes after the dot.
        occursin(r"^(con|prn|aux|nul|com\d|lpt\d)(\.|$)"i, name) && throw(ArgumentError("'$name' is a device on Windows"))
    end
    return String(name)
end

function rename_path(path::String, name::AbstractString)
    to = joinpath(dirname(path), check_name(name))
    to == path && return nothing
    # A different case of the same name is a rename, not a clash, on a
    # filesystem that ignores case.
    (ispath(to) || islink(to)) && lowercase(to) != lowercase(path) &&
        error("there is already an item called $(repr(name)) here")
    Base.Filesystem.rename(path, to)
    return Moved([path => to])
end

function new_folder(dir::String; name = "New folder")
    path = joinpath(dir, free_name(dir, name))
    mkdir(path)
    return Created([path])
end

# ── Copying and moving, with progress ───────────────────────────────────────

"""
A long operation's progress, read by the browser while it runs, and the flag
that cancels it.
"""
mutable struct Progress
    const title::String
    const lock::ReentrantLock
    total::Float64          # bytes to go through, once counted
    done::Float64
    current::String         # the file being worked on
    cancelled::Bool
end
Progress(title) = Progress(title, ReentrantLock(), 0.0, 0.0, "", false)

cancel!(p::Progress) = (@lock p.lock p.cancelled = true; p)
cancelled(p::Progress) = @lock p.lock p.cancelled

struct Cancelled <: Exception end

snapshot(p::Progress) = @lock p.lock Dict{String,Any}(
    "title" => p.title, "total" => p.total, "done" => p.done, "current" => p.current)

# Bytes under `path`: what a copy of it moves.
function tree_size(path::String)
    st = lstat(path)
    islink(st) && return 0.0
    isdir(st) || return Float64(filesize(st))
    total = 0.0
    for e in read_folder(path)
        total += tree_size(join_path(path, e.name))
    end
    return total
end

# One file, in chunks: progress moves while a big file copies, and a cancel
# stops it between chunks (the partial copy is removed).
function copy_file(src::String, dst::String, p::Progress; chunk = 8 * 1024 * 1024)
    @lock p.lock p.current = src
    buffer = Vector{UInt8}(undef, chunk)
    complete = false
    try
        open(src, "r") do from
            open(dst, "w") do to
                while !eof(from)
                    cancelled(p) && throw(Cancelled())
                    n = readbytes!(from, buffer)
                    write(to, view(buffer, 1:n))
                    @lock p.lock p.done += n
                end
            end
        end
        chmod(dst, filemode(src) & 0o7777)
        complete = true
    finally
        complete || rm(dst; force = true)
    end
    return dst
end

function copy_tree(src::String, dst::String, p::Progress)
    st = lstat(src)
    if islink(st)
        symlink(readlink(src), dst; dir_target = isdir(src))
    elseif isdir(st)
        mkdir(dst; mode = filemode(st) & 0o7777)
        for e in Base.Filesystem._readdirx(src)
            copy_tree(joinpath(src, e.name), joinpath(dst, e.name), p)
        end
    else
        copy_file(src, dst, p)
    end
    return dst
end

"""
    paste_targets(paths, dest; copy, conflicts = :ask) -> Vector{Pair{String,String}}

Where each of `paths` goes in `dest`. A copy into its own folder gets a
"- Copy" name. Where a same-named item is already in `dest`, `conflicts`
decides: `:replace` it, `:skip` this one, or `:keep_both` (a numbered name).
"""
function paste_targets(paths::Vector{String}, dest::String; copy::Bool, conflicts::Symbol)
    conflicts in (:replace, :skip, :keep_both) || throw(ArgumentError("conflicts must be :replace, :skip or :keep_both"))
    targets = Pair{String,String}[]
    for src in paths
        within(src, dest) && error("can't put $(basename(src)) into itself")
        if dirname(src) == dest
            copy || continue                       # moving into its own folder: nothing to do
            push!(targets, src => joinpath(dest, free_name(dest, basename(src); copy = true)))
            continue
        end
        to = joinpath(dest, basename(src))
        if ispath(to) || islink(to)
            conflicts === :skip && continue
            conflicts === :keep_both && (to = joinpath(dest, free_name(dest, basename(src))))
        end
        push!(targets, src => to)
    end
    return targets
end

"The names in `paths` that something in `dest` already has (a copy into its own folder is none)."
clashes(paths::Vector{String}, dest::String) =
    [basename(p) for p in paths if dirname(p) != dest && (ispath(joinpath(dest, basename(p))) || islink(joinpath(dest, basename(p))))]

# A replaced item goes to the trash, so replacing is undoable up to the point
# of the trash itself.
function make_room(t::Trash, to::String, trashed::Vector{TrashedItem})
    (ispath(to) || islink(to)) && push!(trashed, trash!(t, to))
end

"""
    copy_paths(trash, targets, progress) -> Vector{Operation}

Copy each `from => to`. What a cancel leaves done stays done (and is returned).
"""
function copy_paths(t::Trash, targets::Vector{Pair{String,String}}, p::Progress)
    @lock p.lock p.total = sum(tree_size(first(x)) for x in targets; init = 0.0)
    copies, trashed = String[], TrashedItem[]
    try
        for (from, to) in targets
            make_room(t, to, trashed)
            copy_tree(from, to, p)
            push!(copies, to)
        end
    catch e
        e isa Cancelled || rethrow()
    end
    return Operation[op for op in (Trashed(trashed), Copied(copies)) if !isempty(op)]
end

"""
    move_paths(trash, targets, progress) -> Vector{Operation}

Move each `from => to`: a rename on one filesystem, a copy and delete across two.
"""
function move_paths(t::Trash, targets::Vector{Pair{String,String}}, p::Progress)
    moves, trashed = Pair{String,String}[], TrashedItem[]
    try
        for (from, to) in targets
            make_room(t, to, trashed)
            if same_device(dirname(from), dirname(to))
                Base.Filesystem.rename(from, to)
            else
                @lock p.lock p.total += tree_size(from)
                copy_tree(from, to, p)
                rm(from; recursive = true)
            end
            push!(moves, from => to)
        end
    catch e
        e isa Cancelled || rethrow()
    end
    return Operation[op for op in (Trashed(trashed), Moved(moves)) if !isempty(op)]
end

# Several operations that one action did (replacing and copying), undone as one.
struct Combined <: Operation
    ops::Vector{Operation}
end
label(op::Combined) = label(op.ops[end])
Base.isempty(op::Combined) = all(isempty, op.ops)
undo(op::Combined, t::Trash) = Combined([undo(o, t) for o in reverse(op.ops)])

combine(ops::Vector{Operation}) = isempty(ops) ? nothing : length(ops) == 1 ? only(ops) : Combined(ops)
