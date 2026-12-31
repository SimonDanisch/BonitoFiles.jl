# The explorer app. Two layers:
#
#   ExplorerState  where a view is (folder, back/forward). `explorer(...)`
#                  keeps the latest place any of its views was in; a new view
#                  (a reload, the app opened in another tab) starts with a copy
#                  of it, and from then on goes its own way.
#   Explorer       one browser's view: its place, the message channels, the
#                  preview pane, the dialogs, and the work that browser is
#                  waiting for (thumbnails, a search, uploads). Made per session.
#
# The browser owns the DOM and the interaction (assets/explorer.js); Julia owns
# the files. They talk through one Observable{Dict} each way: the browser sends
# requests (`handle` methods below, one per message type) and Julia answers with
# listings, thumbnails, search results and progress.

const ExplorerLib = Bonito.ES6Module(joinpath(@__DIR__, "..", "assets", "explorer.js"))

mutable struct ExplorerState
    const context::FilesContext
    const root::String
    dir::String
    const back::Vector{String}
    const forward::Vector{String}
    # View settings this app starts with instead of the user's, until they
    # change them there. Shared by its views.
    const view::Dict{String,Any}
    const lock::ReentrantLock
end

ExplorerState(context::FilesContext, root::String, dir::String, view::Dict{String,Any}) =
    ExplorerState(context, root, dir, String[], String[], view, ReentrantLock())

Base.copy(s::ExplorerState) =
    @lock s.lock ExplorerState(s.context, s.root, s.dir, copy(s.back), copy(s.forward), s.view, ReentrantLock())

# Keep `s`'s place in `latest`, for the next view to start from.
function remember!(latest::ExplorerState, s::ExplorerState)
    dir, back, forward = @lock s.lock (s.dir, copy(s.back), copy(s.forward))
    @lock latest.lock begin
        latest.dir = dir
        copy!(latest.back, back)
        copy!(latest.forward, forward)
    end
end

# The files of one drop: one undo step, selected together once the last is in.
mutable struct UploadBatch
    const dest::String
    pending::Int
    const created::Vector{String}
end

# A file a browser is sending, as it arrives.
mutable struct Upload
    const io::IOStream
    const part::String          # written here, renamed when complete
    const batch::UploadBatch
    const name::String
    const size::Int
    received::Int
end

mutable struct Explorer
    const state::ExplorerState          # this view's place
    const latest::ExplorerState         # the app's, shared by its views
    const session::Session
    const to_julia::Observable{Dict{String,Any}}
    const to_js::Observable{Dict{String,Any}}
    const preview::Observable{Any}
    const sidebar::Observable{Any}
    const dialog::Observable{Any}
    const dialog_open::Observable{Bool}
    const send_lock::ReentrantLock
    const inbox::Channel{Dict{String,Any}}
    # Thumbnails: the browser's latest wish list replaces what is still queued.
    const thumb_lock::ReentrantLock
    const thumb_queue::Vector{Tuple{String,Int,String}}     # path, pixels, key
    const thumb_busy::Set{String}
    const thumb_out::Vector{Dict{String,Any}}
    thumb_workers::Int
    flush_pending::Bool
    # The newest search; an older one still running drops its results.
    search_gen::Int
    search_index_version::Int
    search_msg::Union{Nothing,Dict{String,Any}}
    const uploads::Dict{String,Upload}
    progress::Union{Nothing,Progress}
    watcher::Union{Nothing,FileWatching.FolderMonitor}
    sidebar_items::Vector{Vector{String}}
    closed::Bool
end

function Explorer(latest::ExplorerState, session::Session)
    e = Explorer(copy(latest), latest, session, Observable(Dict{String,Any}()), Observable(Dict{String,Any}()),
                 Observable{Any}(DOM.div()), Observable{Any}(DOM.div()), Observable{Any}(DOM.div()), Observable(false),
                 ReentrantLock(), Channel{Dict{String,Any}}(Inf),
                 ReentrantLock(), Tuple{String,Int,String}[], Set{String}(), Dict{String,Any}[], 0, false,
                 0, -1, nothing, Dict{String,Upload}(), nothing, nothing, Vector{String}[], false)
    # Messages are handled in order, one at a time; whatever takes long (a
    # copy, a search, thumbnails) starts a task of its own.
    errormonitor(Threads.@spawn begin
        for msg in e.inbox
            report_errors(e, msg["type"]) do
                handle(e, Val(Symbol(msg["type"])), msg)
            end
        end
    end)
    on(session, e.to_julia) do msg
        put!(e.inbox, msg)
    end
    slot = index_slot(latest.context, latest.root)
    on(session, slot.version) do _
        rerun_search(e)
    end
    on(session, latest.context.thumbnails.tools.status) do _
        send_tools(e)
    end
    on(session.on_close) do closed
        closed && close(e)
    end
    refresh_sidebar!(e)
    return e
end

function Base.close(e::Explorer)
    e.closed && return
    e.closed = true
    close(e.inbox)
    stop_watching!(e)
    e.progress === nothing || cancel!(e.progress)
    @lock e.thumb_lock empty!(e.thumb_queue)
    for (_, u) in e.uploads
        close(u.io)
        rm(u.part; force = true)
    end
    empty!(e.uploads)
end

"""
    explorer(root = pwd(); start = root, layout = :last, context = files_context()) -> App

A file explorer showing the folder `root` and everything under it, opened at
`start`. Return it from a Bonito app, display it, or return it from
`bt_julia_eval` in BonitoAgents (⤢ opens it in a tab of its own).
`explorer("/")` is the whole disk; on Windows, all drives.

`layout` is what it starts with: `:list`, `:mosaic`, `:contents` (a mosaic when most
files in the folder have a picture to show: images, videos, PDFs, 3D models) or
`:last`, the one used last.
"""
function explorer(root::AbstractString = pwd(); start::AbstractString = root, layout::Symbol = :last,
                  context::FilesContext = files_context())
    root, start = spelled_on_disk(clean_path(root)), spelled_on_disk(clean_path(start))
    isdir(root) || throw(ArgumentError("$root is not a folder"))
    within(root, start) || throw(ArgumentError("$start is not inside $root"))
    dir = isdir(start) ? start : dirname(start)
    state = ExplorerState(context, root, dir, starting_view(dir, layout))
    return App(session -> Explorer(state, session); title = "Files · " * root)
end

function starting_view(dir::String, layout::Symbol)
    layout === :contents && (layout = mostly_pictures(dir) ? :mosaic : :list)
    layout === :last && return Dict{String,Any}()
    layout === :list && return Dict{String,Any}("layout" => "list")
    layout === :mosaic && return Dict{String,Any}("layout" => "grid")
    throw(ArgumentError("layout is :list, :mosaic, :contents or :last, not $(repr(layout))"))
end

function mostly_pictures(dir::String)
    kinds = [file_kind(name) for name in readdir(dir) if !startswith(name, '.') && !isdir(joinpath(dir, name))]
    pictures = count(k -> k isa Union{ImageKind,ConvertedImageKind,VideoKind,PDFKind,MeshKind}, kinds)
    return 2 * pictures > length(kinds)
end

# ── Talking to the browser ──────────────────────────────────────────────────

function send(e::Explorer, msg::Dict{String,Any})
    e.closed && return
    @lock e.send_lock e.to_js[] = msg
    return
end

send(e::Explorer; msg...) = send(e, Dict{String,Any}(string(k) => v for (k, v) in msg))

# A failed request shows its reason in the explorer, where the user looks,
# until dismissed. A bug in this code also goes to the log, with its trace.
function report_errors(f, e::Explorer, what)
    try
        f()
    catch err
        err isa InvalidStateException && e.closed && return
        @error "BonitoFiles: $what failed" exception = (err, catch_backtrace())
        send(e; type = "error", message = sprint(showerror, err))
    end
end

spawn_reported(f, e::Explorer, what) = errormonitor(Threads.@spawn report_errors(f, e, what))

handle(e::Explorer, ::Val{T}, msg) where {T} = error("unknown message type $(repr(String(T)))")

context(e::Explorer) = e.state.context
current_dir(e::Explorer) = @lock e.state.lock e.state.dir

function checked_path(e::Explorer, path::AbstractString)
    p = clean_path(path)
    within(e.state.root, p) || throw(ArgumentError("$p is outside of $(e.state.root)"))
    return p
end

checked_paths(e::Explorer, paths) = String[checked_path(e, p) for p in paths]

# What is about to go somewhere else, or away: never a whole drive.
function movable_paths(e::Explorer, paths)
    checked = checked_paths(e, paths)
    for p in checked
        is_top(p) && throw(ArgumentError("$(base_name(p)) can't be moved, renamed or deleted"))
    end
    return checked
end

# A folder that files are about to go into.
function writable_dir(e::Explorer, path::AbstractString)
    dir = checked_path(e, path)
    Sys.iswindows() && dir == TOP && throw(ArgumentError("$(base_name(dir)) only holds drives: open one first"))
    return dir
end

# ── Folders ─────────────────────────────────────────────────────────────────

function handle(e::Explorer, ::Val{:ready}, msg)
    view = @lock(context(e).user.lock, copy(context(e).user.view))
    @lock e.latest.lock merge!(view, e.latest.view)
    send(e; type = "settings", view,
         root = e.state.root, separator = Base.Filesystem.path_separator)
    show_dir(e, current_dir(e); history = false)
    send_undo(e)
    send_tools(e)
end

function handle(e::Explorer, ::Val{:navigate}, msg)
    path = checked_path(e, msg["path"])
    ispath(path) && (path = spelled_on_disk(path))
    if isdir(path)
        show_dir(e, path; select = get(msg, "select", nothing))
    elseif ispath(path)
        # A file's path opens its folder with the file selected.
        show_dir(e, dirname(path); select = [basename(path)])
    else
        send(e; type = "navigate_error", path = msg["path"], message = "$(msg["path"]) doesn't exist")
    end
end

function handle(e::Explorer, ::Val{:back}, msg)
    s = e.state
    target = @lock s.lock begin
        isempty(s.back) && return
        pushfirst!(s.forward, s.dir)
        pop!(s.back)
    end
    show_dir(e, target; history = false, select = [base_name(current_dir(e))])
end

function handle(e::Explorer, ::Val{:forward}, msg)
    s = e.state
    target = @lock s.lock begin
        isempty(s.forward) && return
        push!(s.back, s.dir)
        popfirst!(s.forward)
    end
    show_dir(e, target; history = false)
end

function handle(e::Explorer, ::Val{:up}, msg)
    dir = current_dir(e)
    dir == e.state.root && return
    show_dir(e, parent_dir(dir); select = [base_name(dir)])
end

handle(e::Explorer, ::Val{:refresh}, msg) = send_listing(e; keep = true)

"Show folder `dir`: list it, watch it, remember the visit."
function show_dir(e::Explorer, dir::String; history = true, select = nothing)
    s = e.state
    # A folder that went away (deleted elsewhere) shows its closest parent.
    while !isdir(dir) && dir != s.root
        dir = parent_dir(dir)
    end
    @lock s.lock begin
        if history && dir != s.dir
            push!(s.back, s.dir)
            length(s.back) > 200 && popfirst!(s.back)
            empty!(s.forward)
        end
        s.dir = dir
    end
    remember!(e.latest, s)
    send_listing(e; select = select)
    watch!(e, dir)
    user = context(e).user
    record_visit!(user, dir)
    save(user)
    refresh_sidebar!(e)
end

function send_listing(e::Explorer; keep = false, select = nothing, rename = nothing)
    s = e.state
    dir = current_dir(e)
    msg = listing_message(list_dir(dir))
    can_back, can_forward = @lock s.lock (!isempty(s.back), !isempty(s.forward))
    merge!(msg, Dict{String,Any}("type" => "listing", "keep" => keep, "select" => select, "rename" => rename,
                                 "can_back" => can_back, "can_forward" => can_forward, "can_up" => dir != s.root))
    send(e, msg)
end

# Changes made outside the explorer show up on their own: the folder is
# watched, and listed again a moment after the last change.
function watch!(e::Explorer, dir::String)
    stop_watching!(e)
    # The drives of a computer are no folder to watch.
    Sys.iswindows() && dir == TOP && return
    monitor = FileWatching.FolderMonitor(dir)
    e.watcher = monitor
    errormonitor(Threads.@spawn begin
        while true
            changed = try
                wait(monitor)
            catch err
                # Closed: the explorer moved on or went away.
                err isa EOFError && break
                rethrow()
            end
            sleep(0.15)
            e.watcher === monitor || break
            report_errors(e, "refresh") do
                current_dir(e) == dir && send_listing(e; keep = true)
            end
        end
    end)
end

function stop_watching!(e::Explorer)
    e.watcher === nothing && return
    close(e.watcher)
    e.watcher = nothing
end

# The path bar's suggestions: the folders (then files) in the typed path's
# folder whose names start with what follows the last '/'.
function handle(e::Explorer, ::Val{:complete}, msg)
    text = String(msg["text"])
    cut = findlast(in(SEPARATORS), text)
    cut === nothing && return send(e; type = "completion", gen = msg["gen"], base = "", items = Any[])
    base = text[1:cut]
    prefix = lowercase(text[nextind(text, cut):end])
    dir = clean_path(base)
    items = Dict{String,Any}[]
    if within(e.state.root, dir) && isdir(dir)
        hidden = startswith(prefix, '.')
        for entry in read_folder(dir)
            name = entry.name
            startswith(lowercase(name), prefix) || continue
            !hidden && startswith(name, '.') && continue
            push!(items, Dict{String,Any}("name" => name, "folder" => isdir(entry)))
        end
        sort!(items; by = i -> (!i["folder"], lowercase(i["name"])))
        length(items) > 200 && resize!(items, 200)
    end
    # A drive's path starts with the drive.
    Sys.iswindows() && dir == TOP && (base = "")
    send(e; type = "completion", gen = msg["gen"], base = base, items = items)
end

# ── The sidebar: favorites and most used folders ────────────────────────────

function refresh_sidebar!(e::Explorer)
    user = context(e).user
    favorites = @lock user.lock copy(user.favorites)
    used = most_used(user)
    filter!(p -> within(e.state.root, p), favorites)
    filter!(p -> within(e.state.root, p), used)
    items = [favorites, used]
    items == e.sidebar_items && return
    e.sidebar_items = items
    e.sidebar[] = sidebar_dom(favorites, used)
end

sidebar_entry(path::String, group::String) =
    DOM.div(kind_icon(FolderKind()), DOM.span(base_name(path); class = "bf-side-name");
            class = "bf-side-item", dataPath = path, dataGroup = group, title = path,
            draggable = group == "favorites" ? "true" : "false")

function sidebar_dom(favorites::Vector{String}, used::Vector{String})
    return DOM.div(
        DOM.div(icon_star(), DOM.span("Favorites"); class = "bf-side-head", dataGroup = "favorites"),
        DOM.div(isempty(favorites) ? DOM.div("Drop folders here to pin them"; class = "bf-side-hint") :
                [sidebar_entry(p, "favorites") for p in favorites]; class = "bf-side-list", dataGroup = "favorites"),
        DOM.div(icon_clock(), DOM.span("Most used"); class = "bf-side-head"),
        DOM.div(isempty(used) ? DOM.div("Folders you open often show here"; class = "bf-side-hint") :
                [sidebar_entry(p, "used") for p in used]; class = "bf-side-list", dataGroup = "used");
        class = "bf-side-content")
end

function handle(e::Explorer, ::Val{:pin}, msg)
    user = context(e).user
    for p in checked_paths(e, msg["paths"])
        isdir(p) && pin!(user, p)
    end
    haskey(msg, "to") && length(msg["paths"]) == 1 && move_pin!(user, checked_path(e, only(msg["paths"])), Int(msg["to"]))
    save(user)
    refresh_sidebar!(e)
end

function handle(e::Explorer, ::Val{:unpin}, msg)
    user = context(e).user
    foreach(p -> unpin!(user, p), checked_paths(e, msg["paths"]))
    save(user)
    refresh_sidebar!(e)
end

function handle(e::Explorer, ::Val{:view}, msg)
    user = context(e).user
    @lock e.latest.lock delete!(e.latest.view, String(msg["key"]))
    set_view!(user, String(msg["key"]), msg["value"])
    save(user)
end

# ── Thumbnails ──────────────────────────────────────────────────────────────

# How many thumbnails are made at once. Most work is in ffmpeg and pdftoppm
# processes, so more than the cores' worth would only queue in the OS.
thumbnail_workers() = clamp(Threads.nthreads(), 2, 8)

function handle(e::Explorer, ::Val{:thumbs}, msg)
    wanted = [(String(item[1]), Int(item[2]), String(item[3])) for item in msg["items"]]
    start = @lock e.thumb_lock begin
        empty!(e.thumb_queue)
        for w in wanted
            w[3] in e.thumb_busy || push!(e.thumb_queue, w)
        end
        n = min(thumbnail_workers() - e.thumb_workers, length(e.thumb_queue))
        e.thumb_workers += n
        n
    end
    for _ in 1:start
        errormonitor(Threads.@spawn thumbnail_worker(e))
    end
end

# `next_thumbnail!` takes the worker off the count when it finds nothing to do: a
# request that comes right then must start another one.
function thumbnail_worker(e::Explorer)
    working = true
    try
        while (working = (job = next_thumbnail!(e)) !== nothing)
            path, px, key = job
            item = thumbnail_message(e, path, px, key)
            schedule_flush = @lock e.thumb_lock begin
                delete!(e.thumb_busy, key)
                push!(e.thumb_out, item)
                first = !e.flush_pending
                e.flush_pending = true
                first
            end
            # Thumbnails go out in batches, every 30 ms: one message per
            # picture would be thousands for a folder of photos.
            schedule_flush && Timer(_ -> report_errors(() -> flush_thumbnails(e), e, "sending thumbnails"), 0.03)
        end
    finally
        working && @lock e.thumb_lock e.thumb_workers -= 1
    end
end

function next_thumbnail!(e::Explorer)
    @lock e.thumb_lock begin
        if isempty(e.thumb_queue) || e.closed
            e.thumb_workers -= 1
            return nothing
        end
        job = popfirst!(e.thumb_queue)
        push!(e.thumb_busy, job[3])
        return job
    end
end

# A thumbnail for the browser: the picture, none (an empty type: show the
# icon), or what the browser needs to render a 3D model itself.
function thumbnail_message(e::Explorer, path::String, px::Int, key::String)
    item = Dict{String,Any}("key" => key, "mime" => "")
    report_errors(e, "thumbnail of $path") do
        checked_path(e, path)
        t = thumbnail(context(e).thumbnails, path, px)
        if t === BROWSER_THUMBNAIL
            item["mime"] = "browser"
            item["url"] = file_url(e.session, path, stat(path))
            item["format"] = extension(basename(path))
            item["refs"] = mesh_references(e.session, path)
        else
            item["mime"] = t.mime
            item["data"] = t.data
        end
    end
    return item
end

# What the tools for thumbnails are doing. Once that is nothing, the browser asks
# again for those that waited for them.
send_tools(e::Explorer) = send(e; type = "tools", message = context(e).thumbnails.tools.status[])

function flush_thumbnails(e::Explorer)
    items = @lock e.thumb_lock begin
        e.flush_pending = false
        out = copy(e.thumb_out)
        empty!(e.thumb_out)
        out
    end
    isempty(items) || send(e; type = "thumbs", items = items)
end

# A 3D model's thumbnail, rendered by the browser.
function handle(e::Explorer, ::Val{:thumb_rendered}, msg)
    path = checked_path(e, msg["path"])
    mime = String(msg["mime"])
    t = isempty(mime) ? NO_THUMBNAIL : Thumbnail(mime, Vector{UInt8}(msg["data"]))
    store_thumbnail!(context(e).thumbnails, path, Int(msg["px"]), t; reason = String(get(msg, "reason", "")))
end

# ── Preview ─────────────────────────────────────────────────────────────────

function handle(e::Explorer, ::Val{:preview}, msg)
    paths = checked_paths(e, msg["paths"])
    gen = msg["gen"]
    dom = isempty(paths) ? preview(e.session, context(e).thumbnails, current_dir(e)) :
          length(paths) == 1 ? preview(e.session, context(e).thumbnails, only(paths)) : preview(paths)
    @lock e.send_lock e.preview[] = DOM.div(dom; class = "bf-pv-wrap", dataGen = gen)
end

# ── Search ──────────────────────────────────────────────────────────────────

# What a query means: a regex, case-sensitive only when it has a capital
# letter; matched against whole paths when it has a '/' (on Windows too).
function search_regex(query::AbstractString)
    flags = any(isuppercase, query) ? "" : "i"
    return Regex(query, flags), occursin('/', query)
end

function handle(e::Explorer, ::Val{:search}, msg)
    gen = Int(msg["gen"])
    e.search_gen = gen
    query = String(msg["query"])
    if isempty(query)
        e.search_msg = nothing
        return
    end
    e.search_msg = msg
    re, paths = try
        search_regex(query)
    catch err
        err isa ErrorException && occursin("PCRE", err.msg) || rethrow()
        return send(e; type = "search_error", gen = gen, message = replace(err.msg, "PCRE compilation error: " => ""))
    end
    scope = checked_path(e, msg["scope"])
    spawn_reported(e, "search") do
        run_search(e, gen, scope, re, paths, query)
    end
end

function rerun_search(e::Explorer)
    msg = e.search_msg
    msg === nothing || put!(e.inbox, merge(msg, Dict{String,Any}("gen" => msg["gen"], "rerun" => true)))
end

handle(e::Explorer, ::Val{:search_cancel}, msg) = (e.search_gen = Int(msg["gen"]); e.search_msg = nothing)

# At most `limit` matches go to the browser; the banner says how many there are.
function run_search(e::Explorer, gen::Int, scope::String, re::Regex, paths::Bool, query::String; limit = 20_000)
    c = context(e)
    root = e.state.root
    ix = current_index(c, root)
    source = "index"
    if ix === nothing || folder_entry(ix, scope) === nothing
        # No index yet: one is being built. A folder below the root is walked
        # now (it is smaller); a search of the whole root waits for the index.
        # So is one the index leaves out, like a network drive.
        if scope == root
            send(e; type = "search_status", gen = gen, indexing = true, found = index_slot(c, root).found[])
            return
        end
        source = "walk"
        ix = build_index(scope)
    end
    found = search(ix, scope, re; paths = paths, limit = limit)
    found === nothing && return
    gen == e.search_gen || return
    matches, total = found
    results = search_message(ix, matches)
    send(e; type = "search_results", gen = gen, query = query, scope = scope, results..., total = total,
         source = source, age = time() - ix.built, indexing = indexing(c, root))
end

# The matches as columns, like a listing; each with its folder, as an index
# into a table of folders (many matches share one).
function search_message(ix::FileIndex, matches::Vector{Int32})
    n = length(matches)
    names = Vector{String}(undef, n)
    dir_ids = Vector{Int32}(undef, n)
    dirs = String[]
    dir_id = Dict{Int32,Int32}()
    for (k, i) in enumerate(matches)
        names[k] = entry_name(ix, i)
        p = ix.parents[i]
        dir_ids[k] = get!(dir_id, p) do
            push!(dirs, p == 0 ? ix.root : entry_path(ix, p))
            Int32(length(dirs) - 1)
        end
    end
    kinds = Vector{UInt8}(undef, n)
    flags = Vector{UInt8}(undef, n)
    sizes = Vector{Float64}(undef, n)
    mtimes = Vector{Float64}(undef, n)
    fill!(k) = ((kinds[k], flags[k], sizes[k], mtimes[k]) = entry_columns(dirs[dir_ids[k]+1], names[k], false))
    chunks = Iterators.partition(1:n, max(256, cld(n, 4 * Threads.nthreads())))
    @sync for chunk in chunks
        Threads.@spawn foreach(fill!, chunk)
    end
    return (names = names, dirs = dirs, dir_ids = dir_ids, kinds = kinds, flags = flags, sizes = sizes, mtimes = mtimes)
end

handle(e::Explorer, ::Val{:reindex}, msg) = (refresh_index_now!(context(e), e.state.root); nothing)

function refresh_index_now!(c::FilesContext, root::String)
    slot = index_slot(c, root)
    @lock c.lock begin
        slot.building === nothing || return
        slot.building = errormonitor(Threads.@spawn refresh_index!(c, slot, root))
    end
end

# ── Changing files ──────────────────────────────────────────────────────────

function done!(e::Explorer, op; select = nothing, message = nothing)
    op === nothing || isempty(op) || push!(context(e).history, op)
    send_undo(e)
    send_listing(e; keep = select === nothing, select = select)
    message === nothing || send(e; type = "status", message = message)
end

function send_undo(e::Explorer)
    h = context(e).history
    send(e; type = "undo", undo = undo_label(h), redo = redo_label(h),
         clipboard = clipboard_message(context(e).clipboard))
end

clipboard_message(::Nothing) = nothing
clipboard_message(c::Clipboard) = Dict{String,Any}("paths" => c.paths, "cut" => c.cut)

function handle(e::Explorer, ::Val{:rename}, msg)
    path = only(movable_paths(e, [msg["path"]]))
    op = rename_path(path, String(msg["name"]))
    done!(e, op; select = [String(msg["name"])])
end

function handle(e::Explorer, ::Val{:new_folder}, msg)
    op = new_folder(writable_dir(e, current_dir(e)))
    push!(context(e).history, op)
    send_undo(e)
    send_listing(e; select = [basename(only(op.paths))], rename = basename(only(op.paths)))
end

function handle(e::Explorer, ::Val{:trash}, msg)
    paths = movable_paths(e, msg["paths"])
    trash = context(e).history.trash
    items = TrashedItem[]
    try
        for p in paths
            push!(items, trash!(trash, p))
        end
    finally
        # What went to the trash before a failure is undoable all the same.
        done!(e, Trashed(items); message = isempty(items) ? nothing :
              "Moved $(count_label(length(items))) to the trash · Ctrl+Z to undo")
    end
end

# Shift+Delete: after the browser's confirmation dialog, gone for good.
function handle(e::Explorer, ::Val{:delete}, msg)
    paths = movable_paths(e, msg["paths"])
    for p in paths
        rm(p; recursive = true)
    end
    done!(e, nothing; message = "Deleted $(count_label(length(paths))) permanently")
end

function handle(e::Explorer, ::Val{:clipboard}, msg)
    paths = checked_paths(e, msg["paths"])
    context(e).clipboard = isempty(paths) ? nothing : Clipboard(paths, Bool(msg["cut"]))
    send_undo(e)
end

function handle(e::Explorer, ::Val{:paste}, msg)
    clip = context(e).clipboard
    clip === nothing && return
    dest = writable_dir(e, get(msg, "dest", current_dir(e)))
    transfer(e, clip.paths, dest, clip.cut ? :move : :copy, msg) do
        # A cut is pasted once; a copy can be pasted again.
        clip.cut && (context(e).clipboard = nothing)
    end
end

# Items dragged onto a folder. Like Windows: within one drive a move, onto
# another a copy; Ctrl makes it a copy, Shift a move.
function handle(e::Explorer, ::Val{:drop}, msg)
    paths = checked_paths(e, msg["paths"])
    dest = writable_dir(e, msg["dest"])
    mode = String(msg["mode"])
    how = mode == "copy" ? :copy : mode == "move" ? :move :
          all(p -> same_device(dirname(p), dest), paths) ? :move : :copy
    transfer(Returns(nothing), e, paths, dest, how, msg)
end

# Copy or move `paths` into `dest`. Same names there first ask what to do;
# the work runs in a task that reports its progress and can be cancelled.
function transfer(after, e::Explorer, paths::Vector{String}, dest::String, how::Symbol, msg)
    isempty(paths) && return
    how === :move && movable_paths(e, paths)
    same = clashes(paths, dest)
    conflicts = Symbol(get(msg, "conflicts", "ask"))
    if !isempty(same) && conflicts === :ask
        return ask_conflicts(e, msg, same, dest)
    end
    conflicts === :ask && (conflicts = :replace)
    e.progress === nothing || error("another copy or move is still running")
    targets = paste_targets(paths, dest; copy = how === :copy, conflicts = conflicts)
    isempty(targets) && return
    p = Progress((how === :copy ? "Copying " : "Moving ") * count_label(length(targets)))
    e.progress = p
    spawn_reported(e, "copying") do
        ticker = Timer(_ -> send(e, merge!(snapshot(p), Dict{String,Any}("type" => "progress"))), 0; interval = 0.25)
        ops = Operation[]
        try
            trash = context(e).history.trash
            ops = how === :copy ? copy_paths(trash, targets, p) : move_paths(trash, targets, p)
            after()
        finally
            close(ticker)
            e.progress = nothing
            send(e; type = "progress", done = true)
            op = combine(ops)
            moved = [basename(last(t)) for t in targets]
            current_dir(e) == dest ? done!(e, op; select = moved) : done!(e, op)
        end
    end
end

handle(e::Explorer, ::Val{:cancel}, msg) = (e.progress === nothing || cancel!(e.progress); nothing)

function ask_conflicts(e::Explorer, msg, same::Vector{String}, dest::String)
    reply(choice) = merge(msg, Dict{String,Any}("conflicts" => choice))
    names = length(same) <= 5 ? join(same, ", ") : join(same[1:4], ", ") * " and $(length(same) - 4) more"
    show_dialog(e, "Replace or skip files",
        DOM.p("$(count_label(length(same))) in $(base_name(dest)) already ", length(same) == 1 ? "has" : "have",
              " the same name: ", DOM.b(names), "."; class = "bf-dialog-text"),
        DOM.div(dialog_button(e, "Replace", "bw-btn bw-btn-danger", reply("replace")),
                dialog_button(e, "Skip these", "bw-btn bw-btn-secondary", reply("skip")),
                dialog_button(e, "Keep both", "bw-btn bw-btn-secondary", reply("keep_both")),
                dialog_button(e, "Cancel", "bw-btn bw-btn-ghost", nothing);
                class = "bf-dialog-buttons"))
end

# A dialog button closes the dialog and sends `reply` (if any) as a request.
dialog_button(e::Explorer, label, class, reply) =
    DOM.button(label; class = class, type = "button", onclick = js"""event => {
        $(e.dialog_open).notify(false);
        const reply = $(reply);
        if (reply) $(e.to_julia).notify(reply);
    }""")

function show_dialog(e::Explorer, title::String, content...)
    @lock e.send_lock begin
        # Closed first: the dialog builds its body when it opens.
        e.dialog_open[] && (e.dialog_open[] = false)
        e.dialog[] = DOM.div(DOM.div(title; class = "bf-dialog-title"), content...; class = "bf-dialog")
        e.dialog_open[] = true
    end
end

function handle(e::Explorer, ::Val{:confirm_delete}, msg)
    paths = movable_paths(e, msg["paths"])
    what = length(paths) == 1 ? DOM.b(basename(only(paths))) : DOM.b(count_label(length(paths)))
    show_dialog(e, "Delete permanently?",
        DOM.p("Permanently delete ", what, "? This can't be undone."; class = "bf-dialog-text"),
        DOM.div(dialog_button(e, "Delete", "bw-btn bw-btn-danger", Dict{String,Any}("type" => "delete", "paths" => paths)),
                dialog_button(e, "Cancel", "bw-btn bw-btn-secondary", nothing);
                class = "bf-dialog-buttons"))
end

function handle(e::Explorer, ::Val{:undo}, msg)
    op = undo!(context(e).history)
    op === nothing && return
    done!(e, nothing; message = "Undone: " * label(op))
end

function handle(e::Explorer, ::Val{:redo}, msg)
    op = redo!(context(e).history)
    op === nothing && return
    done!(e, nothing; message = "Redone: " * label(op))
end

# ── Properties, downloads, uploads ──────────────────────────────────────────

function handle(e::Explorer, ::Val{:properties}, msg)
    paths = checked_paths(e, msg["paths"])
    isempty(paths) && (paths = [current_dir(e)])
    size = Observable("counting…")
    rows = Any[]
    if length(paths) == 1
        path = only(paths)
        st = lstat(path)
        push!(rows, "Name" => base_name(path), "Location" => parent_dir(path),
              "Type" => islink(st) ? "Link to " * readlink(path) : kind_name(isdir(path) ? FolderKind() : file_kind(basename(path))),
              "Size" => size, "Modified" => format_time(st.mtime), "Changed" => format_time(st.ctime))
        # Windows has neither in this form.
        Sys.iswindows() || push!(rows, "Permissions" => string(filemode(st) & 0o7777; base = 8, pad = 4),
                                 "Owner" => string(st.uid, ":", st.gid))
    else
        push!(rows, "Items" => string(length(paths)), "Location" => dirname(first(paths)), "Size" => size)
    end
    show_dialog(e, "Properties",
        DOM.table([DOM.tr(DOM.th(k), DOM.td(v)) for (k, v) in rows]; class = "bf-props"))
    spawn_reported(e, "counting the size") do
        total = sum(tree_size, paths)
        @lock e.send_lock size[] = format_size(total) * " ($(round(Int, total)) bytes)"
    end
end

function handle(e::Explorer, ::Val{:download}, msg)
    path = checked_path(e, msg["path"])
    isfile(path) || error("only files can be downloaded")
    send(e; type = "download", url = file_url(e.session, path, stat(path)), name = basename(path))
end

# Files dropped from the computer the browser runs on, sent in pieces. Each
# piece is acknowledged, which is what paces the browser.
function handle(e::Explorer, ::Val{:upload_start}, msg)
    ids = String[f["id"] for f in msg["files"]]
    started = false
    try
        dest = writable_dir(e, msg["dest"])
        isdir(dest) || error("$dest is not a folder")
        names = [check_name(String(f["name"])) for f in msg["files"]]
        batch = UploadBatch(dest, length(ids), String[])
        for (id, name, f) in zip(ids, names, msg["files"])
            part = joinpath(dest, "." * name * ".part-" * id)
            e.uploads[id] = Upload(open(part, "w"), part, batch, name, Int(f["size"]), 0)
            send(e; type = "upload_ack", id = id, received = 0)
        end
        started = true
    finally
        # A drop that can't start stops in the browser too.
        started || send(e; type = "uploads_stopped", ids = ids)
    end
end

function handle(e::Explorer, ::Val{:upload_chunk}, msg)
    u = e.uploads[msg["id"]]
    u.received += write(u.io, msg["data"])
    send(e; type = "upload_ack", id = msg["id"], received = u.received)
end

function handle(e::Explorer, ::Val{:upload_end}, msg)
    u = pop!(e.uploads, msg["id"])
    close(u.io)
    complete = u.received == u.size
    if complete
        to = joinpath(u.batch.dest, free_name(u.batch.dest, u.name))
        Base.Filesystem.rename(u.part, to)
        push!(u.batch.created, to)
    else
        rm(u.part)
    end
    finished!(e, u.batch)
    complete || error("$(u.name) arrived incomplete ($(u.received) of $(u.size) bytes)")
end

# Cancelled in the browser.
function handle(e::Explorer, ::Val{:upload_abort}, msg)
    u = pop!(e.uploads, msg["id"], nothing)
    u === nothing && return
    close(u.io)
    rm(u.part; force = true)
    finished!(e, u.batch)
end

function finished!(e::Explorer, b::UploadBatch)
    b.pending -= 1
    (b.pending > 0 || isempty(b.created)) && return
    done!(e, Created(b.created); select = current_dir(e) == b.dest ? basename.(b.created) : nothing)
end

handle(e::Explorer, ::Val{:dismiss}, msg) = nothing

# ── Rendering ───────────────────────────────────────────────────────────────

toolbar_button(icon, action, title) =
    DOM.button(icon; class = "bw-btn bw-btn-ghost bf-tool", dataAction = action, title = title, type = "button")

function context_menu()
    item(label, action; when = "", shortcut = "", danger = false) =
        DOM.div(DOM.span(label), DOM.span(shortcut; class = "bf-shortcut");
                class = "bw-menu-item" * (danger ? " bw-menu-danger" : ""), dataAction = action, dataWhen = when)
    sep(when = "") = DOM.div(; class = "bw-menu-sep", dataWhen = when)
    return DOM.div(
        item("Open", "open"; when = "one", shortcut = "Enter"),
        item("Download", "download"; when = "file"),
        sep("some"),
        item("Cut", "cut"; when = "some", shortcut = "Ctrl+X"),
        item("Copy", "copy"; when = "some", shortcut = "Ctrl+C"),
        item("Paste", "paste"; when = "clipboard", shortcut = "Ctrl+V"),
        item("Copy path", "copy_path"; shortcut = "Ctrl+Shift+C"),
        sep(),
        item("Rename", "rename"; when = "one", shortcut = "F2"),
        item("Delete", "trash"; when = "some", shortcut = "Del", danger = true),
        item("Delete permanently", "delete"; when = "some", shortcut = "Shift+Del", danger = true),
        sep(),
        item("Pin to Favorites", "pin"; when = "folders"),
        item("Unpin", "unpin"; when = "pinned"),
        item("New folder", "new_folder"; when = "none", shortcut = "Ctrl+Shift+N"),
        item("Select all", "select_all"; when = "none", shortcut = "Ctrl+A"),
        sep(),
        item("Properties", "properties"; shortcut = "Alt+Enter");
        class = "bf-context", role = "menu")
end

function Bonito.jsrender(session::Session, e::Explorer)
    tools = DOM.div(
        toolbar_button(icon_back(), "back", "Back (Alt+Left)"),
        toolbar_button(icon_forward(), "forward", "Forward (Alt+Right)"),
        toolbar_button(icon_up(), "up", "Up (Alt+Up)"),
        toolbar_button(icon_refresh(), "refresh", "Refresh (F5)");
        class = "bf-nav")
    pathbar = DOM.div(
        DOM.input(; type = "text", class = "bf-path-input", spellcheck = "false", autocomplete = "off",
                  title = "Path (Ctrl+L)", var"aria-label" = "Path"),
        DOM.div(; class = "bf-complete", role = "listbox");
        class = "bf-pathbar")
    searchbox = DOM.div(icon_search(),
        DOM.input(; type = "text", class = "bf-search-input", spellcheck = "false", autocomplete = "off",
                  placeholder = "Search (regex)", title = "Search names by regex (Ctrl+F); a '/' searches whole paths",
                  var"aria-label" = "Search");
        class = "bf-search")
    commands = DOM.div(
        toolbar_button(icon_new_folder(), "new_folder", "New folder (Ctrl+Shift+N)"),
        DOM.span(; class = "bf-sep"),
        toolbar_button(icon_cut(), "cut", "Cut (Ctrl+X)"),
        toolbar_button(icon_copy(), "copy", "Copy (Ctrl+C)"),
        toolbar_button(icon_paste(), "paste", "Paste (Ctrl+V)"),
        toolbar_button(icon_rename(), "rename", "Rename (F2)"),
        toolbar_button(icon_delete(), "trash", "Delete (Del)"),
        DOM.span(; class = "bf-sep"),
        toolbar_button(icon_undo(), "undo", "Undo (Ctrl+Z)"),
        toolbar_button(icon_redo(), "redo", "Redo (Ctrl+Y)"),
        DOM.span(; class = "bf-grow"),
        toolbar_button(icon_sort(), "sort_menu", "Sort by"),
        toolbar_button(icon_hidden(), "hidden", "Hidden files (Ctrl+H)"),
        toolbar_button(icon_list(), "list", "List (Ctrl+Shift+6)"),
        toolbar_button(icon_grid(), "grid", "Mosaic (Ctrl+Shift+2)"),
        DOM.input(; type = "range", class = "bf-scale", min = "16", max = "64", step = "1",
                  title = "Icon size (Ctrl+mouse wheel)", var"aria-label" = "Icon size"),
        toolbar_button(icon_preview(), "preview", "Preview pane (Alt+P)");
        class = "bf-commands")
    sort_menu = DOM.div(
        [DOM.div(label; class = "bw-menu-item", dataSort = key)
         for (key, label) in ("name" => "Name", "mtime" => "Date modified", "type" => "Type", "size" => "Size")]...,
        DOM.div(; class = "bw-menu-sep"),
        DOM.div("Ascending"; class = "bw-menu-item", dataOrder = "asc"),
        DOM.div("Descending"; class = "bw-menu-item", dataOrder = "desc");
        class = "bf-context bf-sort-menu", role = "menu")
    header = DOM.div(
        DOM.div("Name"; class = "bf-col bf-col-name", dataSort = "name"),
        DOM.div("Folder"; class = "bf-col bf-col-dir", dataSort = "dir"),
        DOM.div("Date modified"; class = "bf-col bf-col-mtime", dataSort = "mtime"),
        DOM.div("Type"; class = "bf-col bf-col-type", dataSort = "type"),
        DOM.div("Size"; class = "bf-col bf-col-size", dataSort = "size");
        class = "bf-header")
    scroller = DOM.div(DOM.div(; class = "bf-sizer"), DOM.div(; class = "bf-band"); class = "bf-scroller", tabindex = "0")
    content = DOM.div(DOM.div(; class = "bf-banner"), header, scroller, DOM.div(; class = "bf-empty");
                      class = "bf-content")
    sidebar = DOM.div(e.sidebar; class = "bf-sidebar")
    previewpane = DOM.div(DOM.div(; class = "bf-preview-nav"), e.preview; class = "bf-preview")
    status = DOM.div(
        DOM.span(; class = "bf-status-count"),
        DOM.span(; class = "bf-status-selection"),
        DOM.span(; class = "bf-status-message"),
        DOM.span(; class = "bf-grow"),
        DOM.span(DOM.span(; class = "bf-progress-text"),
                 DOM.span(DOM.span(; class = "bf-progress-fill"); class = "bf-progress-bar"),
                 DOM.button("Cancel"; class = "bw-btn bw-btn-ghost bw-btn-sm", dataAction = "cancel");
                 class = "bf-progress"),
        DOM.span(; class = "bf-status-index");
        class = "bf-status")
    dialog = BonitoWidgets.Modal(() -> e.dialog[], e.dialog_open)
    root = DOM.div(
        FILES_STYLES, kind_icons(),
        DOM.div(tools, pathbar, searchbox; class = "bf-top"),
        commands,
        DOM.div(sidebar, DOM.div(; class = "bf-split bf-split-side"), content,
                DOM.div(; class = "bf-split bf-split-preview"), previewpane; class = "bf-main"),
        status, context_menu(), sort_menu, dialog;
        class = "bf-root", tabindex = "-1")
    mesh = Bonito.url(session, MeshLib)
    init = js"""
    $(ExplorerLib).then(m => {
        new m.Explorer($(root), $(e.to_julia), $(e.to_js), $(e.dialog_open), $(mesh));
    })
    """
    return Bonito.jsrender(session, DOM.div(root, init; class = "bf-host"))
end
