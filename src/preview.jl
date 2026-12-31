# The preview pane: what a file holds, shown the way the browser shows it best.
# Media the browser reads itself, from a URL (range requests, so a video
# seeks without coming over whole); text, tables and notebooks are read here
# and sent as a page. One method of `preview_body` per kind.

const HighlightLib = Bonito.ES6Module(joinpath(@__DIR__, "..", "assets", "highlight.js"))
const MeshLib = Bonito.ES6Module(joinpath(@__DIR__, "..", "assets", "meshview.js"))

# A URL the browser reads the file from. The version keeps the browser's cache
# from showing a file as it was before an edit.
file_url(session::Session, path::String, st) =
    string(Bonito.url(session, Bonito.Asset(path)), "?v=", round(Int, st.mtime * 1000), "-", filesize(st))

format_size(bytes::Real) =
    bytes < 1024 ? "$(round(Int, bytes)) bytes" :
    bytes < 1024^2 ? "$(round(bytes / 1024; digits = 1)) KB" :
    bytes < 1024^3 ? "$(round(bytes / 1024^2; digits = 1)) MB" : "$(round(bytes / 1024^3; digits = 2)) GB"

# In the machine's time zone.
format_time(t::Real) = Libc.strftime("%Y-%m-%d %H:%M", t)

kind_name(::FolderKind) = "Folder"
kind_name(::ImageKind) = "Image"
kind_name(::ConvertedImageKind) = "Image"
kind_name(::VideoKind) = "Video"
kind_name(::AudioKind) = "Audio"
kind_name(::PDFKind) = "PDF document"
kind_name(::MeshKind) = "3D model"
kind_name(::TextKind) = "Text"
kind_name(::MarkdownKind) = "Markdown"
kind_name(::TableKind) = "Table"
kind_name(::NotebookKind) = "Jupyter notebook"
kind_name(::HTMLKind) = "Web page"
kind_name(::ArchiveKind) = "Archive"
kind_name(::OtherKind) = "File"

"""
    preview(session, cache, path) -> DOM

The preview pane's content for the file or folder at `path`.
"""
function preview(session::Session, cache::ThumbnailCache, path::String)
    st = stat(path)
    ispath(st) || return preview_message("$(basename(path)) is gone")
    kind = isdir(st) ? FolderKind() : file_kind(basename(path))
    details = isdir(st) ? kind_name(kind) : string(kind_name(kind), " · ", format_size(filesize(st)))
    head = DOM.div(DOM.div(basename(path); class = "bf-pv-name", title = path),
                   DOM.div(details, " · ", format_time(st.mtime); class = "bf-pv-meta");
                   class = "bf-pv-head")
    body = try
        preview_body(kind, session, cache, path, st)
    catch e
        # A file this preview can't read (permissions, a broken format) says so
        # in the pane, where the user is looking.
        e isa Union{MethodError,UndefVarError,TypeError} && rethrow()
        preview_message("Can't preview this: " * sprint(showerror, e))
    end
    return DOM.div(head, body; class = "bf-pv", dataKind = string(nameof(typeof(kind))))
end

"The preview of several selected items: how many, and their size."
function preview(paths::Vector{String})
    sts = stat.(paths)
    files = count(isfile, sts)
    size = sum((filesize(s) for s in sts if isfile(s)); init = 0)
    return DOM.div(DOM.div("$(length(paths)) items selected"; class = "bf-pv-name"),
                   DOM.div(files == length(paths) ? format_size(size) :
                           "$(length(paths) - files) folders, $files files · $(format_size(size))";
                           class = "bf-pv-meta");
                   class = "bf-pv bf-pv-many")
end

preview_message(text) = DOM.div(text; class = "bf-pv-message")

function preview_body(::FolderKind, session, cache, path, st)
    n = length(Base.Filesystem._readdirx(path))
    return preview_message(n == 1 ? "1 item" : "$n items")
end

preview_body(::ImageKind, session, cache, path, st) =
    DOM.div(DOM.img(; src = file_url(session, path, st), class = "bf-pv-image", alt = basename(path));
            class = "bf-pv-media bf-checker")

# The browser can't draw these: a large JPEG made from it instead.
function preview_body(::ConvertedImageKind, session, cache, path, st)
    t = thumbnail(cache, path, 2048)
    t === WAITING_THUMBNAIL && return preview_message("The tool that shows this is being fetched. Select it again in a minute.")
    isempty(t.data) && return preview_message("No preview for this image")
    return DOM.div(DOM.img(; src = Bonito.url(session, Bonito.BinaryAsset(t.data, t.mime)), class = "bf-pv-image");
                   class = "bf-pv-media bf-checker")
end

preview_body(::VideoKind, session, cache, path, st) =
    DOM.div(DOM.video(; src = file_url(session, path, st), controls = true, preload = "metadata",
                      class = "bf-pv-video"); class = "bf-pv-media")

preview_body(::AudioKind, session, cache, path, st) =
    DOM.div(DOM.audio(; src = file_url(session, path, st), controls = true, preload = "metadata",
                      class = "bf-pv-audio"); class = "bf-pv-media")

preview_body(::PDFKind, session, cache, path, st) =
    DOM.iframe(; src = file_url(session, path, st), class = "bf-pv-frame", title = basename(path))

# A page runs in an origin of its own: it can't reach the explorer around it.
preview_body(::HTMLKind, session, cache, path, st) =
    DOM.iframe(; src = file_url(session, path, st), class = "bf-pv-frame", sandbox = "allow-scripts",
               title = basename(path))

mesh_tool(label, action, title) =
    DOM.button(label; class = "bw-btn bw-btn-secondary bw-btn-sm", type = "button", title = title,
               dataMeshAction = action, dataOn = "0")

function preview_body(::MeshKind, session, cache, path, st)
    tools = DOM.div(mesh_tool("Reset", "reset", "Frame the model again"),
                    mesh_tool("Wireframe", "wire", "Show the triangles' edges"),
                    mesh_tool("Flat", "flat", "Flat shading"); class = "bf-mesh-tools")
    node = DOM.div(DOM.canvas(; class = "bf-mesh-canvas"), tools, DOM.div(""; class = "bf-mesh-status");
                   class = "bf-pv-mesh")
    url = file_url(session, path, st)
    refs = mesh_references(session, path)
    format = extension(basename(path))
    return DOM.div(node, js"""$(MeshLib).then(m => m.mount($(node), $(url), $(format), $(refs)))""";
                   class = "bf-pv-media")
end

# What a model names next to it, as name => URL: a glTF's buffers and
# textures, an OBJ's material file and its textures. The browser's loaders ask
# for them by those names.
function mesh_references(session::Session, path::String)
    dir = dirname(path)
    names = String[]
    ext = extension(basename(path))
    if ext == "gltf"
        gltf = JSON.parsefile(path)
        for list in ("buffers", "images"), item in get(gltf, list, [])
            uri = get(item, "uri", nothing)
            uri isa AbstractString && !startswith(uri, "data:") && push!(names, uri)
        end
    elseif ext == "obj"
        for line in eachline(path)
            startswith(line, "mtllib ") || continue
            mtl = strip(line[8:end])
            push!(names, mtl)
            mtlpath = referenced_file(dir, mtl)
            mtlpath === nothing && continue
            for l in eachline(mtlpath)
                m = match(r"^\s*(map_\w+|bump|disp|decal|refl)\s+(?:-\S+\s+\S+\s+)*(\S+)\s*$", l)
                m === nothing || push!(names, m[2])
            end
        end
    end
    refs = Dict{String,String}()
    for name in unique(names)
        file = referenced_file(dir, name)
        file === nothing || (refs[name] = file_url(session, file, stat(file)))
    end
    return refs
end

# The file a model names, or `nothing`. Models made on Windows often name
# their textures in another case than the files have ("SP_LUK.JPG" for
# "sp_luk.JPG"), and with backslashes; such a name is found too.
function referenced_file(dir::String, name::AbstractString)
    file = normpath(joinpath(dir, replace(unescape_uri(name), '\\' => '/')))
    isfile(file) && return file
    folder = dirname(file)
    isdir(folder) || return nothing
    target = lowercase(basename(file))
    entries = readdir(folder)
    found = findfirst(n -> lowercase(n) == target, entries)
    return found === nothing ? nothing : joinpath(folder, entries[found])
end

# A relative URI in a model file, as the file name it stands for.
unescape_uri(s::AbstractString) = replace(s, r"%([0-9A-Fa-f]{2})" => m -> string(Char(parse(UInt8, m[2:3]; base = 16))))

const CODE_LANGUAGES = Dict("jl" => "julia", "py" => "python", "js" => "javascript", "mjs" => "javascript",
    "ts" => "typescript", "tsx" => "typescript", "jsx" => "javascript", "json" => "json", "toml" => "ini",
    "ini" => "ini", "cfg" => "ini", "yaml" => "yaml", "yml" => "yaml", "xml" => "xml", "svg" => "xml",
    "c" => "c", "h" => "c", "cpp" => "cpp", "hpp" => "cpp", "cc" => "cpp", "cu" => "cpp", "rs" => "rust",
    "go" => "go", "java" => "java", "kt" => "kotlin", "swift" => "swift", "rb" => "ruby", "lua" => "lua",
    "r" => "r", "sh" => "bash", "bash" => "bash", "zsh" => "bash", "ps1" => "powershell", "css" => "css",
    "scss" => "scss", "sql" => "sql", "tex" => "latex", "diff" => "diff", "patch" => "diff", "md" => "markdown",
    "glsl" => "glsl", "frag" => "glsl", "vert" => "glsl", "cmake" => "cmake", "mk" => "makefile",
    "makefile" => "makefile", "dockerfile" => "dockerfile")

# The start of a file, and whether there is more of it.
function read_start(path::String, st; bytes = 256 * 1024)
    data = open(io -> read(io, bytes), path)
    return data, filesize(st) > bytes
end

looks_binary(data::Vector{UInt8}) = UInt8(0) in view(data, 1:min(length(data), 8192))

function preview_body(::Union{TextKind,OtherKind}, session, cache, path, st)
    data, more = read_start(path, st)
    looks_binary(data) && return hexdump(data)
    text = String(data)
    lang = get(CODE_LANGUAGES, extension(basename(path)), "")
    code = DOM.code(text; class = isempty(lang) ? "" : "language-$lang")
    block = DOM.pre(code; class = "bf-pv-code")
    note = more ? DOM.div("The first $(format_size(length(data))) of $(format_size(filesize(st)))"; class = "bf-pv-note") : nothing
    return DOM.div(block, note, isempty(lang) ? nothing : js"""$(HighlightLib).then(h => h.highlight($(code), $(lang)))""";
                   class = "bf-pv-text")
end

function hexdump(data::Vector{UInt8}; bytes = 1024)
    io = IOBuffer()
    for start in 1:16:min(length(data), bytes)
        row = data[start:min(start + 15, end)]
        print(io, string(start - 1; base = 16, pad = 8), "  ")
        foreach(b -> print(io, string(b; base = 16, pad = 2), ' '), row)
        print(io, "   "^(16 - length(row)), ' ', String(map(b -> 0x20 <= b < 0x7f ? Char(b) : '.', row)), '\n')
    end
    return DOM.div(DOM.pre(String(take!(io)); class = "bf-pv-code"); class = "bf-pv-text")
end

function preview_body(::MarkdownKind, session, cache, path, st)
    data, more = read_start(path, st)
    return DOM.div(Markdown.parse(String(data)); class = "bf-pv-markdown")
end

# CSV and TSV, split on the delimiter outside quotes.
function split_row(line::AbstractString, delim::Char)
    cells = String[]
    cell = IOBuffer()
    quoted = false
    chars = collect(line)
    i = 1
    while i <= length(chars)
        c = chars[i]
        if c == '"'
            if quoted && i < length(chars) && chars[i+1] == '"'
                write(cell, '"')
                i += 1
            else
                quoted = !quoted
            end
        elseif c == delim && !quoted
            push!(cells, String(take!(cell)))
        else
            write(cell, c)
        end
        i += 1
    end
    push!(cells, String(take!(cell)))
    return cells
end

function preview_body(::TableKind, session, cache, path, st; max_rows = 300)
    data, more = read_start(path, st)
    delim = extension(basename(path)) == "tsv" ? '\t' : ','
    lines = collect(Iterators.take(eachline(IOBuffer(data)), max_rows + 1))
    isempty(lines) && return preview_message("Empty")
    rows = [split_row(l, delim) for l in lines]
    head = DOM.tr([DOM.th(c) for c in rows[1]])
    body = [DOM.tr([DOM.td(c) for c in r]) for r in rows[2:end]]
    return DOM.div(DOM.table(DOM.thead(head), DOM.tbody(body); class = "bf-pv-table"); class = "bf-pv-tablewrap")
end

cell_source(x::AbstractString) = String(x)
cell_source(x::AbstractVector) = join(x)

function preview_body(::NotebookKind, session, cache, path, st)
    nb = JSON.parsefile(path)
    lang = get(get(get(nb, "metadata", Dict()), "kernelspec", Dict()), "language", "julia")
    cells = map(get(nb, "cells", [])) do cell
        source = cell_source(get(cell, "source", ""))
        if get(cell, "cell_type", "") == "markdown"
            return DOM.div(Markdown.parse(source); class = "bf-nb-cell bf-pv-markdown")
        end
        code = DOM.code(source; class = "language-$lang")
        outputs = map(get(cell, "outputs", [])) do out
            data = get(out, "data", Dict())
            haskey(data, "image/png") &&
                return DOM.img(; src = "data:image/png;base64," * replace(cell_source(data["image/png"]), "\n" => ""), class = "bf-nb-image")
            text = haskey(data, "text/plain") ? cell_source(data["text/plain"]) : cell_source(get(out, "text", ""))
            return DOM.pre(text; class = "bf-nb-output")
        end
        return DOM.div(DOM.pre(code; class = "bf-pv-code"), outputs,
                       js"""$(HighlightLib).then(h => h.highlight($(code), $(lang)))"""; class = "bf-nb-cell")
    end
    return DOM.div(cells; class = "bf-pv-notebook")
end

function preview_body(::ArchiveKind, session, cache, path, st)
    return preview_message("Archive · $(format_size(filesize(st)))")
end
