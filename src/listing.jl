# A folder's entries as columns, the shape the browser sorts and draws from:
# one array per property, so 100 000 entries are a few typed arrays on the wire
# rather than 100 000 objects.

# Flags per entry, a bit each.
const FLAG_LINK = 0x01      # a symbolic link (its kind and size are the target's)
const FLAG_BROKEN = 0x02    # a link to nothing, or an entry `stat` can't read
const FLAG_HIDDEN = 0x04    # a dot file

struct Listing
    dir::String
    names::Vector{String}
    kinds::Vector{UInt8}
    flags::Vector{UInt8}
    sizes::Vector{Float64}       # bytes; Float64, which the browser gets as a typed array
    mtimes::Vector{Float64}      # seconds since the epoch
end

Base.length(l::Listing) = length(l.names)

# One entry's columns, from its folder and its directory entry. A link shows
# what it points to; one that points nowhere, or an entry that can't be read,
# is a plain file with the broken flag.
function entry_columns(dir::String, name::String, islink::Bool)
    st = readable_stat(joinpath(dir, name))
    flags = (islink ? FLAG_LINK : 0x00) | (startswith(name, '.') ? FLAG_HIDDEN : 0x00)
    (st === nothing || !ispath(st)) && return (kind_code(OtherKind()), flags | FLAG_BROKEN, 0.0, 0.0)
    kind = isdir(st) ? FolderKind() : file_kind(name)
    return (kind_code(kind), flags, isdir(st) ? 0.0 : Float64(filesize(st)), st.mtime)
end

# `stat`, or `nothing` where it fails: a link that loops, or an entry we may
# list but not look at. A missing file is no failure (`ispath` is false).
function readable_stat(path::String)
    return try
        stat(path)
    catch e
        e isa Base.IOError || rethrow()
        nothing
    end
end

"""
    list_dir(dir; parallel_from = 2048) -> Listing

The entries of `dir` with their kind, flags, size and modification time. A
folder of `parallel_from` entries or more is listed by several tasks (below
that, spawning them costs more than it saves).
"""
function list_dir(dir::AbstractString; parallel_from::Integer = 2048)
    dir = String(dir)
    # `_readdirx` gives each entry's type from the directory itself, so a link
    # is known without a `stat` (Julia 1.12+).
    entries = Base.Filesystem._readdirx(dir)
    n = length(entries)
    names = [e.name for e in entries]
    kinds = Vector{UInt8}(undef, n)
    flags = Vector{UInt8}(undef, n)
    sizes = Vector{Float64}(undef, n)
    mtimes = Vector{Float64}(undef, n)
    fill!(i) = ((kinds[i], flags[i], sizes[i], mtimes[i]) = entry_columns(dir, names[i], islink(entries[i])))
    if n < parallel_from
        foreach(fill!, 1:n)
    else
        chunks = Iterators.partition(1:n, cld(n, 4 * Threads.nthreads()))
        @sync for chunk in chunks
            Threads.@spawn foreach(fill!, chunk)
        end
    end
    return Listing(dir, names, kinds, flags, sizes, mtimes)
end

# What the browser gets: the columns, under the names its code reads.
listing_message(l::Listing) = Dict{String,Any}(
    "dir" => l.dir, "names" => l.names, "kinds" => l.kinds, "flags" => l.flags,
    "sizes" => l.sizes, "mtimes" => l.mtimes)

# A path made absolute and plain: `~` expanded, `.`/`..` and doubled or
# trailing separators gone.
function clean_path(path::AbstractString)
    p = expanduser(strip(path))
    p = normpath(isabspath(p) ? p : abspath(p))
    return length(p) > 1 ? rstrip(p, '/') |> String : String(p)
end

"Whether `path` is `root` or inside it."
function within(root::AbstractString, path::AbstractString)
    root == "/" && return true
    return path == root || startswith(path, root * "/")
end
