# Thumbnails: made on the machine the files are on, once per file version and
# size, and kept on disk (and the most recent in memory), so a folder seen once
# shows its pictures at once the next time. 3D models are the exception in
# where they are made: the browser renders them on its GPU with the 3D
# preview's loaders and sends the picture back (`store_thumbnail!`), and from
# then on they come from this cache like any other.
#
# The key is the path, modification time, size and the thumbnail's size step:
# an edited file gets a new thumbnail, an unchanged one is never redone. A file
# that can't have one (a broken image, a format nothing here reads) gets a
# marker holding the reason, so it isn't tried on every scroll.

"A thumbnail's bytes and their type; no bytes: the file has none, show its icon."
struct Thumbnail
    mime::String
    data::Vector{UInt8}
end

const NO_THUMBNAIL = Thumbnail("", UInt8[])
# The tool that makes it is being fetched: ask again when it is here.
const WAITING_THUMBNAIL = Thumbnail("waiting", UInt8[])

# Thumbnail sizes (the longer side, in pixels): a request is rounded up to one.
const THUMBNAIL_STEPS = (64, 128, 256, 512, 1024, 2048)
thumbnail_step(px::Integer) = something(findfirst(>=(px), THUMBNAIL_STEPS), length(THUMBNAIL_STEPS)) |> i -> THUMBNAIL_STEPS[i]

mutable struct ThumbnailCache
    const dir::String
    const lock::ReentrantLock
    const memory::Dict{String,Thumbnail}
    const order::Vector{String}          # memory's keys, oldest first
    bytes::Int
    const limit::Int                     # bytes kept in memory
    const tools::MediaTools
end
ThumbnailCache(dir::String; limit = 128 * 1024^2, tools::MediaTools = MediaTools(joinpath(dir, "media-tools"))) =
    ThumbnailCache(dir, ReentrantLock(), Dict{String,Thumbnail}(), String[], 0, limit, tools)

thumbnail_key(path::String, mtime::Float64, size::Float64, step::Int) =
    bytes2hex(SHA.sha1(string(path, '\0', mtime, '\0', size, '\0', step)))

const THUMBNAIL_EXTENSIONS = Dict("image/jpeg" => "jpg", "image/png" => "png", "image/svg+xml" => "svg")
const THUMBNAIL_MIMES = Dict(v => k for (k, v) in THUMBNAIL_EXTENSIONS)

function remember!(c::ThumbnailCache, key::String, t::Thumbnail)
    @lock c.lock begin
        haskey(c.memory, key) && return t
        c.memory[key] = t
        push!(c.order, key)
        c.bytes += length(t.data)
        while c.bytes > c.limit && !isempty(c.order)
            old = popfirst!(c.order)
            c.bytes -= length(c.memory[old].data)
            delete!(c.memory, old)
        end
    end
    return t
end

function from_disk(c::ThumbnailCache, key::String)
    folder = joinpath(c.dir, key[1:2])
    for (ext, mime) in THUMBNAIL_MIMES
        file = joinpath(folder, key * "." * ext)
        isfile(file) && return Thumbnail(mime, read(file))
    end
    isfile(joinpath(folder, key * ".none")) && return NO_THUMBNAIL
    return nothing
end

function to_disk(c::ThumbnailCache, key::String, t::Thumbnail, reason::String)
    folder = joinpath(c.dir, key[1:2])
    file = joinpath(folder, key * "." * (isempty(t.data) ? "none" : THUMBNAIL_EXTENSIONS[t.mime]))
    replace_file(io -> write(io, isempty(t.data) ? reason : t.data), file)
    return nothing
end

"""
    thumbnail(cache, path, px) -> Thumbnail

The thumbnail of the file at `path`, at most `px` pixels on its longer side
(rounded up to a size step), from memory, from disk, or made now.
"""
function thumbnail(c::ThumbnailCache, path::String, px::Integer)
    st = stat(path)
    isfile(st) || return NO_THUMBNAIL
    step = thumbnail_step(px)
    key = thumbnail_key(path, st.mtime, Float64(filesize(st)), step)
    cached = @lock c.lock get(c.memory, key, nothing)
    cached === nothing || return cached
    stored = from_disk(c, key)
    stored === nothing || return remember!(c, key, stored)
    kind = file_kind(basename(path))
    made_in_browser(kind) && return BROWSER_THUMBNAIL
    name = tool_for(kind, path)
    tool = isempty(name) ? `` : find_tool(c.tools, name)
    if tool === nothing
        # A small picture is one the browser can shrink itself. Not kept on disk:
        # it gets a thumbnail once the tool is here.
        mime = get(DRAWN_BY_BROWSER, extension(basename(path)), "")
        isempty(mime) || filesize(st) > 2 * 1024^2 || return remember!(c, key, Thumbnail(mime, read(path)))
        fetch_tools!(c.tools)
        return WAITING_THUMBNAIL
    end
    made, reason = try
        something(make_thumbnail(kind, tool, path, step), NO_THUMBNAIL), "no thumbnail for this kind"
    catch e
        # A mistake in this code is a bug to see, not a file without a picture.
        e isa Union{InterruptException,MethodError,UndefVarError,TypeError} && rethrow()
        # The file is what it is (truncated, an odd codec): its icon stands in,
        # and the reason stays in the marker for whoever looks.
        NO_THUMBNAIL, sprint(showerror, e)
    end
    to_disk(c, key, made, reason)
    return remember!(c, key, made)
end

# Kinds whose thumbnail the browser makes: Julia answers with this marker, the
# browser renders the file and hands the picture to `store_thumbnail!`.
const BROWSER_THUMBNAIL = Thumbnail("browser", UInt8[])
made_in_browser(::FileKind) = false
made_in_browser(::MeshKind) = true

"""
    store_thumbnail!(cache, path, px, thumbnail; reason = "")

Keep a thumbnail the browser made (a 3D model it rendered), for the file as it
is now. `NO_THUMBNAIL` with a `reason` records that it couldn't make one.
"""
function store_thumbnail!(c::ThumbnailCache, path::String, px::Integer, t::Thumbnail; reason::String = "")
    isempty(t.data) || haskey(THUMBNAIL_EXTENSIONS, t.mime) || throw(ArgumentError("a thumbnail can't be $(t.mime)"))
    st = stat(path)
    key = thumbnail_key(path, st.mtime, Float64(filesize(st)), thumbnail_step(px))
    to_disk(c, key, t, reason)
    return remember!(c, key, t)
end

# ── Pixels ──────────────────────────────────────────────────────────────────

# Area-average downscale to fit `step` × `step`: every source pixel counts once,
# so fine detail turns into the right shade instead of aliasing.
function fit(img::AbstractMatrix, step::Int)
    h, w = size(img)
    scale = step / max(h, w)
    scale >= 1 && return img
    oh, ow = max(1, round(Int, h * scale)), max(1, round(Int, w * scale))
    # Channel sums, premultiplied by alpha so a transparent pixel's colour
    # doesn't bleed into its neighbours, and the count of pixels in each.
    sums = zeros(Float32, 4, oh, ow)
    counts = zeros(Float32, oh, ow)
    for x in 1:w
        ox = min(ow, (x - 1) * ow ÷ w + 1)
        for y in 1:h
            oy = min(oh, (y - 1) * oh ÷ h + 1)
            c = convert(ColorTypes.RGBA{Float32}, img[y, x])
            a = ColorTypes.alpha(c)
            sums[1, oy, ox] += ColorTypes.red(c) * a
            sums[2, oy, ox] += ColorTypes.green(c) * a
            sums[3, oy, ox] += ColorTypes.blue(c) * a
            sums[4, oy, ox] += a
            counts[oy, ox] += 1
        end
    end
    return [average_pixel(view(sums, :, y, x), counts[y, x]) for y in 1:oh, x in 1:ow]
end

function average_pixel(sum, n)
    a = sum[4]
    a == 0 && return ColorTypes.RGBA{FixedPointNumbers.N0f8}(0, 0, 0, 0)
    return ColorTypes.RGBA{FixedPointNumbers.N0f8}(clamp(sum[1] / a, 0, 1), clamp(sum[2] / a, 0, 1),
                                                   clamp(sum[3] / a, 0, 1), clamp(a / n, 0, 1))
end

opaque(img::AbstractMatrix{<:ColorTypes.TransparentColor}) = all(c -> ColorTypes.alpha(c) >= 1, img)
opaque(::AbstractMatrix) = true

function encode(img::AbstractMatrix)
    if opaque(img)
        rgb = map(c -> convert(ColorTypes.RGB{FixedPointNumbers.N0f8}, c), img)
        return Thumbnail("image/jpeg", JpegTurbo.jpeg_encode(rgb; quality = 85))
    end
    io = IOBuffer()
    PNGFiles.save(io, img)
    return Thumbnail("image/png", take!(io))
end

# ── Per kind ────────────────────────────────────────────────────────────────

# The tool that makes the thumbnail of a file, "" when none is needed.
tool_for(::FileKind, path::String) = ""
tool_for(::Union{VideoKind,ConvertedImageKind}, path::String) = "ffmpeg"
tool_for(::PDFKind, path::String) = "pdftoppm"
tool_for(::ImageKind, path::String) = haskey(DRAWN_BY_BROWSER, extension(basename(path))) ? "ffmpeg" : ""

# Pictures no package here decodes, but the browser does.
const DRAWN_BY_BROWSER = Dict("gif" => "image/gif", "webp" => "image/webp", "avif" => "image/avif",
                              "bmp" => "image/bmp", "ico" => "image/x-icon", "apng" => "image/apng")

# `tool` is how to run `tool_for(kind, path)`.
make_thumbnail(::FileKind, tool::Cmd, path::String, step::Int) = nothing

function make_thumbnail(::ImageKind, tool::Cmd, path::String, step::Int)
    ext = extension(basename(path))
    if ext in ("jpg", "jpeg", "jfif")
        # The decoder scales by 1/8 steps itself: a 24 MP photo decodes small.
        # The step is for the longer side, so the ratio comes from that.
        hw = open(jpeg_size, path)
        ratio = hw === nothing ? 1 : min(8, cld(8 * step, maximum(hw))) // 8
        return encode(fit(JpegTurbo.jpeg_decode(path; scale_ratio = ratio), step))
    elseif ext == "png"
        return encode(fit(PNGFiles.load(path), step))
    elseif ext == "svg"
        # The browser draws it at any size (an <img> runs none of its scripts).
        return filesize(path) <= 2 * 1024^2 ? Thumbnail("image/svg+xml", read(path)) : nothing
    end
    return ffmpeg_thumbnail(tool, path, step)
end

# A JPEG's height and width, from its frame header; `nothing` when there is
# none before the image data.
function jpeg_size(io::IO)
    (read(io, UInt8), read(io, UInt8)) == (0xff, 0xd8) || return nothing
    while !eof(io)
        read(io, UInt8) == 0xff || return nothing
        marker = read(io, UInt8)
        while marker == 0xff         # fill bytes
            marker = read(io, UInt8)
        end
        (marker == 0x01 || 0xd0 <= marker <= 0xd7) && continue   # markers without a length
        marker == 0xda && return nothing                          # the image data starts
        len = Int(ntoh(read(io, UInt16)))
        # Frame headers: baseline, progressive, lossless, arithmetic (not DHT, JPG, DAC).
        if 0xc0 <= marker <= 0xcf && marker ∉ (0xc4, 0xc8, 0xcc)
            skip(io, 1)              # sample precision
            height = Int(ntoh(read(io, UInt16)))
            width = Int(ntoh(read(io, UInt16)))
            return (height, width)
        end
        skip(io, len - 2)
    end
    return nothing
end

make_thumbnail(::ConvertedImageKind, tool::Cmd, path::String, step::Int) = ffmpeg_thumbnail(tool, path, step)

# `thumbnail` picks a frame that shows something out of the first 30 (not the
# black one a video so often starts with).
make_thumbnail(::VideoKind, tool::Cmd, path::String, step::Int) =
    ffmpeg_thumbnail(tool, path, step; filter = "thumbnail=30,")

function make_thumbnail(::PDFKind, tool::Cmd, path::String, step::Int)
    data = run_output(`$tool -f 1 -l 1 -scale-to $step -jpeg -singlefile $path`)
    return Thumbnail("image/jpeg", data)
end

function ffmpeg_thumbnail(ffmpeg::Cmd, path::String, step::Int; filter = "")
    scale = "scale=w=$step:h=$step:force_original_aspect_ratio=decrease"
    data = run_output(`$ffmpeg -v error -i $path -frames:v 1 -vf $(filter * scale) -f image2pipe -c:v mjpeg -q:v 3 -`)
    isempty(data) && error("ffmpeg made no frame of $path")
    return Thumbnail("image/jpeg", data)
end

# A tool's standard output; a tool that hangs on an odd file is stopped after
# `timeout` seconds, and a failure reports what the tool said.
function run_output(cmd::Cmd; timeout = 30)
    out, err = IOBuffer(), IOBuffer()
    process = run(pipeline(cmd; stdout = out, stderr = err); wait = false)
    timer = Timer(_ -> process_running(process) && kill(process), timeout)
    wait(process)
    close(timer)
    success(process) || error(first(cmd.exec) |> basename, " failed: ", strip(String(take!(err))))
    return take!(out)
end
