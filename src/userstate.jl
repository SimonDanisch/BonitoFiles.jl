# What the explorer remembers between runs: pinned favorites, how often and how
# recently each folder was opened (for "Most used"), and the view settings. One
# JSON file, rewritten whole (it is small).

"""
    replace_file(write_to, file)

Write `file` anew with `write_to(io)`. It lands in a temporary file of this one
write, renamed at the end: a crash leaves the previous version, and explorers
that write at the same time, in other processes too, don't touch each other's.
"""
function replace_file(write_to, file::String)
    tmp = tempname(mkpath(dirname(file)))
    try
        open(write_to, tmp, "w")
        Base.rename(tmp, file)
    finally
        rm(tmp; force = true)
    end
    return file
end

# A folder's use: a score that halves every `half_life` without visits, plus one
# per visit, so a folder used daily last month ranks below one used today.
struct Visit
    score::Float64
    last::Float64
end

const VIEW_DEFAULTS = Dict{String,Any}(
    "layout" => "list",          # "list" | "grid"
    "list_scale" => 20,          # icon size in the list, px
    "grid_scale" => 96,          # icon size in the mosaic, px
    "sort" => "name",            # "name" | "mtime" | "type" | "size"
    "descending" => false,
    "hidden" => false,           # show dot files
    "preview" => true,           # the preview pane is open
    "preview_width" => 360,
    "sidebar_width" => 200,
)

mutable struct UserState
    file::Union{Nothing,String}   # nothing: kept in memory only
    favorites::Vector{String}
    visits::Dict{String,Visit}
    view::Dict{String,Any}
    lock::ReentrantLock
end

UserState(file = nothing) = UserState(file, String[], Dict{String,Visit}(), copy(VIEW_DEFAULTS), ReentrantLock())

function load_user_state(file::String)
    isfile(file) || return UserState(file)
    data = JSON.parsefile(file)
    s = UserState(file)
    append!(s.favorites, String.(get(data, "favorites", String[])))
    for (path, v) in get(data, "visits", Dict())
        s.visits[String(path)] = Visit(Float64(v["score"]), Float64(v["last"]))
    end
    for (k, v) in get(data, "view", Dict())
        haskey(VIEW_DEFAULTS, k) && (s.view[String(k)] = v)
    end
    return s
end

function save(s::UserState)
    s.file === nothing && return s
    # Written under the lock: of two saves the later one is what stays.
    @lock s.lock begin
        data = Dict("favorites" => s.favorites,
                    "visits" => Dict(p => Dict("score" => v.score, "last" => v.last) for (p, v) in s.visits),
                    "view" => s.view)
        replace_file(io -> print(io, JSON.json(data)), s.file)
    end
    return s
end

decayed(v::Visit, now::Float64, half_life::Float64) = v.score * 0.5^((now - v.last) / half_life)

# Remembers at most `keep` folders: the least used go first.
function record_visit!(s::UserState, dir::String; now = time(), half_life = 7 * 86400.0, keep = 400)
    @lock s.lock begin
        v = get(s.visits, dir, Visit(0.0, now))
        s.visits[dir] = Visit(decayed(v, now, half_life) + 1, now)
        if length(s.visits) > keep
            ranked = sort!(collect(s.visits); by = p -> decayed(p[2], now, half_life))
            foreach(p -> delete!(s.visits, p[1]), ranked[1:(length(s.visits) - keep)])
        end
    end
    return s
end

"The `n` most used folders that still exist and aren't favorites, most used first."
function most_used(s::UserState; n = 8, now = time(), half_life = 7 * 86400.0)
    ranked = @lock s.lock sort!([(decayed(v, now, half_life), p) for (p, v) in s.visits
                                 if !(p in s.favorites)]; rev = true)
    return String[p for (_, p) in Iterators.take(Iterators.filter(x -> isdir(x[2]), ranked), n)]
end

function pin!(s::UserState, dir::String)
    @lock s.lock (dir in s.favorites || push!(s.favorites, dir))
    return s
end

function unpin!(s::UserState, dir::String)
    @lock s.lock filter!(!=(dir), s.favorites)
    return s
end

# A favorite dragged to position `to` (1-based) in the list.
function move_pin!(s::UserState, dir::String, to::Int)
    @lock s.lock begin
        i = findfirst(==(dir), s.favorites)
        i === nothing && error("$dir is not a favorite")
        deleteat!(s.favorites, i)
        insert!(s.favorites, clamp(to, 1, length(s.favorites) + 1), dir)
    end
    return s
end

function set_view!(s::UserState, key::String, value)
    haskey(VIEW_DEFAULTS, key) || error("no view setting $(repr(key))")
    @lock s.lock s.view[key] = value
    return s
end
