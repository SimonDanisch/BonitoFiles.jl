# A name index of a whole tree, for regex search that answers at once. One
# walk of the tree, kept in depth-first order: every folder's contents follow
# it, and its whole subtree is one contiguous range (`index + 1 : ends[index]`).
# A search in a folder scans that slice only, split over the threads. The names
# are packed back to back in one String, so millions of entries cost a few
# arrays rather than millions of objects.
#
# The index is saved to the cache folder and loaded on the next start; a walk
# refreshes it in the background when it is older than the context allows.

struct FileIndex
    root::String
    names::String               # every name, back to back
    offsets::Vector{UInt32}     # name i is the bytes offsets[i]+1 : offsets[i+1]
    parents::Vector{Int32}      # the folder an entry is in; 0: the root
    ends::Vector{Int32}         # a folder's last descendant; an entry's own index for a file
    folders::BitVector
    built::Float64              # when the walk ran
    unreadable::Int             # folders the walk could not list
end

Base.length(ix::FileIndex) = length(ix.parents)

# A SubString ends at the START of its last character: the byte before the
# next name, stepped back to where that character begins.
entry_name(ix::FileIndex, i::Integer) =
    SubString(ix.names, Int(ix.offsets[i]) + 1, prevind(ix.names, Int(ix.offsets[i+1]) + 1))

function entry_path(ix::FileIndex, i::Integer)
    parts = SubString{String}[]
    while i != 0
        push!(parts, entry_name(ix, i))
        i = ix.parents[i]
    end
    return foldl(join_path, reverse!(parts); init = ix.root)
end

# ── Walking ─────────────────────────────────────────────────────────────────

# A folder as the walk found it: its subfolders and the names of everything
# else in it.
struct WalkedFolder
    name::String
    folders::Vector{WalkedFolder}
    files::Vector{String}
end

# Filesystems that hold no user files (kernel views) or that a walk must not
# crawl (network shares): their mount points are skipped.
const SKIPPED_FILESYSTEMS = Set(["proc", "sysfs", "devtmpfs", "devpts", "cgroup", "cgroup2", "securityfs",
    "debugfs", "tracefs", "fusectl", "configfs", "pstore", "bpf", "mqueue", "hugetlbfs", "autofs",
    "binfmt_misc", "efivarfs", "ramfs", "nsfs", "rpc_pipefs", "nfsd", "nfs", "nfs4", "cifs", "smb3",
    "smbfs", "fuse.sshfs", "fuse.rclone", "9p", "davfs", "fuse.gvfsd-fuse", "fuse.portal"])

"""
    skipped_paths() -> Set{String}

Where an index walk does not go: kernel and network filesystems (from
/proc/mounts), and btrfs snapshots (`/.snapshots`, a copy of the system each).
On Windows network drives, the recycle bins and the system's own folders.
"""
function skipped_paths()
    if Sys.iswindows()
        tops = [join_path(TOP, d.name) for d in drives()]
        system = ["\$Recycle.Bin", "\$RECYCLE.BIN", "System Volume Information"]
        return Set([filter(t -> drive_type(t) === :network, tops); [joinpath(t, name) for t in tops for name in system]])
    end
    skip = Set(["/proc", "/sys", "/dev", "/run", "/.snapshots"])
    Sys.islinux() && isfile("/proc/mounts") || return skip
    for line in eachline("/proc/mounts")
        fields = split(line)
        length(fields) >= 3 || continue
        fields[3] in SKIPPED_FILESYSTEMS && push!(skip, unescape_mount(fields[2]))
    end
    return skip
end

# /proc/mounts writes a space in a path as \040.
unescape_mount(s) = replace(s, r"\\([0-7]{3})" => m -> string(Char(parse(Int, m[2:end]; base = 8))))

function walk_folder(path::String, name::String, skip::Set{String}, unreadable::Threads.Atomic{Int},
                     count::Threads.Atomic{Int})
    entries = try
        read_folder(path)
    catch e
        e isa Base.IOError || rethrow()
        Threads.atomic_add!(unreadable, 1)
        return WalkedFolder(name, WalkedFolder[], String[])
    end
    Threads.atomic_add!(count, length(entries))
    subdirs = String[]
    files = String[]
    for e in entries
        # A link is listed, never followed: a link to `/` would walk the disk again.
        if isdir(e) && !islink(e) && !(join_path(path, e.name) in skip)
            push!(subdirs, e.name)
        else
            push!(files, e.name)
        end
    end
    tasks = [Threads.@spawn walk_folder(join_path(path, d), d, skip, unreadable, count) for d in subdirs]
    return WalkedFolder(name, fetch.(tasks), files)
end

function flatten!(ix_names::IOBuffer, offsets, parents, ends, folders, f::WalkedFolder, parent::Int32)
    for d in f.folders
        write(ix_names, d.name)
        push!(offsets, position(ix_names))
        push!(parents, parent)
        push!(folders, true)
        push!(ends, 0)
        me = Int32(length(parents))
        flatten!(ix_names, offsets, parents, ends, folders, d, me)
        ends[me] = length(parents)
    end
    for name in f.files
        write(ix_names, name)
        push!(offsets, position(ix_names))
        push!(parents, parent)
        push!(folders, false)
        push!(ends, length(parents))
    end
end

"""
    build_index(root; skip = skipped_paths(), count = Threads.Atomic{Int}(0)) -> FileIndex

Walk `root` (threads share the folders) and index every name under it.
`count` rises as entries are found, for a progress display.
"""
function build_index(root::AbstractString; skip::Set{String} = skipped_paths(),
                     count::Threads.Atomic{Int} = Threads.Atomic{Int}(0))
    root = clean_path(root)
    started = time()
    unreadable = Threads.Atomic{Int}(0)
    tree = walk_folder(root, "", skip, unreadable, count)
    io = IOBuffer()
    offsets, parents, ends, folders = UInt32[0], Int32[], Int32[], BitVector()
    flatten!(io, offsets, parents, ends, folders, tree, Int32(0))
    position(io) < typemax(UInt32) || error("the names under $root don't fit an index (over 4 GB)")
    return FileIndex(root, String(take!(io)), offsets, parents, ends, folders, started, unreadable[])
end

# ── Saving ──────────────────────────────────────────────────────────────────

const INDEX_MAGIC = "BonitoFiles index 1\n"

index_file(cache::String, root::String) = joinpath(cache, "index", bytes2hex(SHA.sha1(root)) * ".bin")

function save(ix::FileIndex, file::String)
    return replace_file(file) do io
        write(io, INDEX_MAGIC)
        write(io, Int64(ncodeunits(ix.root)), ix.root, ix.built, Int64(ix.unreadable))
        write(io, Int64(length(ix)), Int64(ncodeunits(ix.names)))
        write(io, ix.names, ix.offsets, ix.parents, ix.ends)
        write(io, ix.folders.chunks)
    end
end

function load_index(file::String)
    open(file, "r") do io
        String(read(io, ncodeunits(INDEX_MAGIC))) == INDEX_MAGIC || error("$file is not an index of this version")
        root = String(read(io, read(io, Int64)))
        built = read(io, Float64)
        unreadable = Int(read(io, Int64))
        n, nbytes = read(io, Int64), read(io, Int64)
        names = String(read(io, nbytes))
        offsets = read!(io, Vector{UInt32}(undef, n + 1))
        parents = read!(io, Vector{Int32}(undef, n))
        ends = read!(io, Vector{Int32}(undef, n))
        folders = BitVector(undef, n)
        read!(io, folders.chunks)
        return FileIndex(root, names, offsets, parents, ends, folders, built, unreadable)
    end
end

# ── Searching ───────────────────────────────────────────────────────────────

# The index of the folder at `path` (0: the root), or nothing when the index
# has no such folder. A folder's children follow it; a child folder's subtree
# is skipped in one step.
function folder_entry(ix::FileIndex, path::String)
    within(ix.root, path) || return nothing
    i = Int32(0)
    for part in names_below(ix.root, path)
        j = i + Int32(1)
        last = i == 0 ? Int32(length(ix)) : ix.ends[i]
        found = nothing
        while j <= last
            if ix.parents[j] == i && ix.folders[j] && entry_name(ix, j) == part
                found = j
                break
            end
            j = ix.ends[j] + Int32(1)
        end
        found === nothing && return nothing
        i = found
    end
    return i
end

# The full path of each entry of `range`, made one entry at a time from its
# folder's: the folders on the way down are a stack, since the order is
# depth-first.
struct PathWalk
    ix::FileIndex
    range::UnitRange{Int}
end

function Base.iterate(w::PathWalk, state = nothing)
    if state === nothing
        isempty(w.range) && return nothing
        i = first(w.range)
        stack = Pair{Int32,String}[]
        p = w.ix.parents[i]
        while p != 0                        # the first entry's folders, outermost first
            pushfirst!(stack, p => "")
            p = w.ix.parents[p]
        end
        for k in eachindex(stack)
            f = first(stack[k])
            stack[k] = f => join_path(k == 1 ? w.ix.root : last(stack[k-1]), entry_name(w.ix, f))
        end
    else
        i, stack = state
        i > last(w.range) && return nothing
    end
    parent = w.ix.parents[i]
    while !isempty(stack) && first(stack[end]) != parent
        pop!(stack)
    end
    path = join_path(isempty(stack) ? w.ix.root : last(stack[end]), entry_name(w.ix, i))
    w.ix.folders[i] && push!(stack, Int32(i) => path)
    return (i, path), (i + 1, stack)
end

"""
    search(ix, scope, regex; paths = false, limit = 50_000) -> (matches, total)

The entries under folder `scope` whose name (or, with `paths`, whose full path)
`regex` matches (a path with `/` between its names, on Windows too): up to `limit` entry indices in index order, and how many
matched in all. `nothing` when `scope` is not in the index.
"""
function search(ix::FileIndex, scope::String, re::Regex; paths::Bool = false, limit::Int = 50_000)
    s = folder_entry(ix, scope)
    s === nothing && return nothing
    range = Int(s) + 1 : (s == 0 ? length(ix) : Int(ix.ends[s]))
    isempty(range) && return (Int32[], 0)
    chunks = collect(Iterators.partition(range, max(4096, cld(length(range), 8 * Threads.nthreads()))))
    found = Vector{Vector{Int32}}(undef, length(chunks))
    @sync for (k, chunk) in enumerate(chunks)
        Threads.@spawn found[k] = paths ?
            Int32[i for (i, path) in PathWalk(ix, chunk) if occursin(re, slashed(path))] :
            Int32[i for i in chunk if occursin(re, entry_name(ix, i))]
    end
    total = sum(length, found)
    matches = reduce(vcat, found)
    return (length(matches) > limit ? matches[1:limit] : matches, total)
end
