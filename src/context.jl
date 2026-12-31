# What every explorer in a Julia process shares: the thumbnail cache, the
# search indexes, the undo history, the clipboard, and the favorites, most used
# folders and view settings. Copying in one explorer and pasting in another
# works, and an index built for one search serves every later one.

"Items copied or cut, waiting for a paste."
struct Clipboard
    paths::Vector{String}
    cut::Bool
end

# One index root's state: the index (once there is one), the walk refreshing
# it, how far that walk is, and a counter explorers listen to, to search again
# when a new index is in.
mutable struct IndexSlot
    index::Union{Nothing,FileIndex}
    building::Union{Nothing,Task}
    const found::Threads.Atomic{Int}
    const version::Observable{Int}
end
IndexSlot() = IndexSlot(nothing, nothing, Threads.Atomic{Int}(0), Observable(0))

"""
    FilesContext(; cache, state, trash = system_trash(), index_max_age = 600)

What explorers share. `cache` holds thumbnails and search indexes, `state` is
the file with favorites, most used folders and view settings. An index older
than `index_max_age` seconds is refreshed in the background when searched.
"""
mutable struct FilesContext
    const cache::String
    const user::UserState
    const history::History
    const thumbnails::ThumbnailCache
    const indexes::Dict{String,IndexSlot}
    const lock::ReentrantLock
    clipboard::Union{Nothing,Clipboard}
    const index_max_age::Float64
end

function FilesContext(; cache::AbstractString = default_cache_dir(), state::AbstractString = default_state_file(),
                      trash::Trash = system_trash(), index_max_age::Real = 600)
    return FilesContext(String(cache), load_user_state(String(state)), History(trash),
                        ThumbnailCache(joinpath(cache, "thumbnails"); tools = MediaTools(joinpath(cache, "media-tools"))),
                        Dict{String,IndexSlot}(), ReentrantLock(),
                        nothing, Float64(index_max_age))
end

default_cache_dir() =
    Sys.iswindows() ? joinpath(get(ENV, "LOCALAPPDATA", joinpath(homedir(), "AppData", "Local")), "BonitoFiles") :
    Sys.isapple() ? joinpath(homedir(), "Library", "Caches", "BonitoFiles") :
    joinpath(get(ENV, "XDG_CACHE_HOME", joinpath(homedir(), ".cache")), "BonitoFiles")

default_state_file() =
    Sys.iswindows() ? joinpath(get(ENV, "APPDATA", joinpath(homedir(), "AppData", "Roaming")), "BonitoFiles", "state.json") :
    Sys.isapple() ? joinpath(homedir(), "Library", "Application Support", "BonitoFiles", "state.json") :
    joinpath(get(ENV, "XDG_DATA_HOME", joinpath(homedir(), ".local", "share")), "BonitoFiles", "state.json")

# The context of explorers made without one: created on first use, one per process.
const DEFAULT_CONTEXT = Base.OncePerProcess{FilesContext}(FilesContext)

"The `FilesContext` explorers share by default."
files_context() = DEFAULT_CONTEXT()

# ── Indexes ─────────────────────────────────────────────────────────────────

function index_slot(c::FilesContext, root::String)
    return @lock c.lock get!(IndexSlot, c.indexes, root)
end

"""
    current_index(context, root) -> Union{Nothing,FileIndex}

The index of `root` there is now: in memory, else from the cache folder. A
missing or stale one starts a walk in the background (`index_slot(...).version`
counts up when it is in).
"""
function current_index(c::FilesContext, root::String)
    slot = index_slot(c, root)
    @lock c.lock begin
        if slot.index === nothing
            file = index_file(c.cache, root)
            isfile(file) && (slot.index = load_index(file))
        end
        stale = slot.index === nothing || time() - slot.index.built > c.index_max_age
        if stale && slot.building === nothing
            slot.building = errormonitor(Threads.@spawn refresh_index!(c, slot, root))
        end
        return slot.index
    end
end

function refresh_index!(c::FilesContext, slot::IndexSlot, root::String)
    try
        slot.found[] = 0
        ix = build_index(root; count = slot.found)
        save(ix, index_file(c.cache, root))
        @lock c.lock slot.index = ix
        slot.version[] += 1
    finally
        @lock c.lock slot.building = nothing
    end
end

indexing(c::FilesContext, root::String) = @lock c.lock index_slot(c, root).building !== nothing
