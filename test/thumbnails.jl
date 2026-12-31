# Thumbnails: made per kind, cached in memory and on disk per file version and
# size step, and a marker with the reason for files that can't have one.
using BonitoFiles, Test
using BonitoFiles: MediaTools, find_tool, ThumbnailCache, Thumbnail, thumbnail, store_thumbnail!, thumbnail_step, thumbnail_key, jpeg_size,
    NO_THUMBNAIL, BROWSER_THUMBNAIL, WAITING_THUMBNAIL, JpegTurbo, PNGFiles, ColorTypes, FixedPointNumbers
using BonitoFiles.ColorTypes: RGB, RGBA
using BonitoFiles.FixedPointNumbers: N0f8

const RGB8 = RGB{N0f8}

gradient(h, w) = [RGB8(y / h, x / w, 0.5) for y in 1:h, x in 1:w]

# The size of a thumbnail's picture, decoded from its bytes.
picture_size(t::Thumbnail) =
    t.mime == "image/jpeg" ? size(JpegTurbo.jpeg_decode(t.data)) :
    t.mime == "image/png" ? size(PNGFiles.load(IOBuffer(t.data))) :
    error("no picture in a $(t.mime) thumbnail")

# A one-page PDF with a filled square, its cross-reference table at the right offsets.
function write_pdf(path)
    objects = ["<< /Type /Catalog /Pages 2 0 R >>",
               "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
               "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] /Contents 4 0 R >>"]
    stream = "0 0 1 rg 20 20 60 60 re f"
    push!(objects, "<< /Length $(sizeof(stream)) >>\nstream\n$stream\nendstream")
    io = IOBuffer()
    print(io, "%PDF-1.4\n")
    offsets = Int[]
    for (i, o) in enumerate(objects)
        push!(offsets, position(io))
        print(io, i, " 0 obj\n", o, "\nendobj\n")
    end
    xref = position(io)
    print(io, "xref\n0 ", length(objects) + 1, "\n0000000000 65535 f \n")
    foreach(o -> print(io, lpad(o, 10, '0'), " 00000 n \n"), offsets)
    print(io, "trailer\n<< /Size ", length(objects) + 1, " /Root 1 0 R >>\nstartxref\n", xref, "\n%%EOF\n")
    write(path, take!(io))
    return path
end

@testset "thumbnails" begin
    dir = mktempdir()
    cache = ThumbnailCache(joinpath(dir, "cache"))

    @test thumbnail_step(1) == 64 && thumbnail_step(64) == 64 && thumbnail_step(65) == 128
    @test thumbnail_step(5000) == 2048

    @testset "jpeg" begin
        photo = joinpath(dir, "photo.jpg")
        write(photo, JpegTurbo.jpeg_encode(gradient(600, 800)))
        t = thumbnail(cache, photo, 100)
        @test t.mime == "image/jpeg"
        # Fits 128 × 128 (the step 100 rounds up to), keeping the aspect ratio.
        h, w = picture_size(t)
        @test w == 128 && h == 96
        # Asked again: the same thumbnail, from memory.
        @test thumbnail(cache, photo, 120) === t
        # A new cache on the same folder reads it from disk.
        fresh = ThumbnailCache(cache.dir)
        @test thumbnail(fresh, photo, 100).data == t.data
        # An edited file gets a new one.
        write(photo, JpegTurbo.jpeg_encode(gradient(100, 400)))
        t2 = thumbnail(cache, photo, 100)
        @test picture_size(t2) == (32, 128)
    end

    @testset "a wide jpeg" begin
        # The step is the longer side: a strip 2000 × 100 decodes at 1/8, without
        # JpegTurbo's warning that no ratio makes both sides reach the step.
        strip = joinpath(dir, "strip.jpg")
        write(strip, JpegTurbo.jpeg_encode(gradient(100, 2000)))
        @test open(jpeg_size, strip) == (100, 2000)
        t = @test_logs thumbnail(cache, strip, 256)
        @test picture_size(t) == (13, 256)
        @test jpeg_size(IOBuffer(UInt8[0x89, 0x50, 0x4e, 0x47])) === nothing
    end

    @testset "png keeps transparency" begin
        img = [RGBA{N0f8}(1, 0, 0, x > 50 ? 1 : 0) for y in 1:100, x in 1:100]
        clear = joinpath(dir, "clear.png")
        PNGFiles.save(clear, img)
        t = thumbnail(cache, clear, 64)
        @test t.mime == "image/png" && picture_size(t) == (64, 64)
        decoded = PNGFiles.load(IOBuffer(t.data))
        @test ColorTypes.alpha(decoded[32, 1]) == 0 && ColorTypes.alpha(decoded[32, 64]) == 1
        # A transparent pixel's colour doesn't bleed into its opaque neighbours.
        @test ColorTypes.red(decoded[32, 64]) == 1
        # An opaque png becomes a jpeg.
        solid = joinpath(dir, "solid.png")
        PNGFiles.save(solid, gradient(50, 50))
        @test thumbnail(cache, solid, 64).mime == "image/jpeg"
    end

    @testset "svg is sent as it is" begin
        svg = joinpath(dir, "shape.svg")
        write(svg, """<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><rect width="10" height="10"/></svg>""")
        t = thumbnail(cache, svg, 256)
        @test t.mime == "image/svg+xml" && t.data == read(svg)
    end

    @testset "the tools for videos and PDFs" begin
        # A machine without them: fetched once, when the first such file shows up.
        bare = ThumbnailCache(joinpath(dir, "bare"))
        pdf = write_pdf(joinpath(dir, "first.pdf"))
        small = joinpath(dir, "small.bmp")
        write(small, "BM, a picture the browser draws itself")
        # Without its system folder, Windows starts no program at all.
        bare_path = Sys.iswindows() ? joinpath(ENV["SystemRoot"], "System32") : ""
        withenv("PATH" => bare_path) do
            @test find_tool(bare.tools, "pdftoppm") === nothing
            drawn = thumbnail(bare, small, 64)
            @test drawn.mime == "image/bmp" && drawn.data == read(small)
            @test bare.tools.status[] == ""                            # nothing fetched for that
            @test thumbnail(bare, pdf, 64) === WAITING_THUMBNAIL
            @test occursin("once", bare.tools.status[])
            @test timedwait(() -> bare.tools.status[] == "", 600) === :ok
            @test thumbnail(bare, pdf, 64).mime == "image/jpeg"
            # Another process finds the fetched ones.
            again = MediaTools(bare.tools.dir)
            @test find_tool(again, "ffmpeg") !== nothing && find_tool(again, "pdftoppm") !== nothing
        end
        # One that can't fetch them says so, and leaves it for a while.
        blocked = MediaTools(joinpath(write_pdf(joinpath(dir, "a file")), "tools"))
        @test_logs (:error, r"failed") match_mode = :any begin
            BonitoFiles.fetch_tools!(blocked)
            @test timedwait(() -> startswith(blocked.status[], "No thumbnails"), 60) === :ok
        end
        BonitoFiles.fetch_tools!(blocked)
        @test !blocked.fetching
        merge!(cache.tools.commands, BonitoFiles.fetched_tools(bare.tools.dir))
    end

    @testset "video" begin
        video = joinpath(dir, "clip.mp4")
        ffmpeg = find_tool(cache.tools, "ffmpeg")
        run(`$ffmpeg -v error -f lavfi -i testsrc=duration=1:size=320x240:rate=10 -pix_fmt yuv420p $video`)
        t = thumbnail(cache, video, 64)
        @test t.mime == "image/jpeg" && picture_size(t) == (48, 64)
    end

    @testset "pdf" begin
        pdf = write_pdf(joinpath(dir, "page.pdf"))
        t = thumbnail(cache, pdf, 256)
        @test t.mime == "image/jpeg"
        h, w = picture_size(t)
        @test w == 256 && h == 128
    end

    @testset "files without one" begin
        # A broken image: its icon stands in, and the marker says why.
        broken = joinpath(dir, "broken.jpg")
        write(broken, rand(UInt8, 300))
        @test thumbnail(cache, broken, 64) === NO_THUMBNAIL
        st = stat(broken)
        key = thumbnail_key(broken, st.mtime, Float64(st.size), 64)
        marker = joinpath(cache.dir, key[1:2], key * ".none")
        @test isfile(marker) && !isempty(read(marker, String))
        # Kept: the next ask doesn't try again.
        @test thumbnail(ThumbnailCache(cache.dir), broken, 64) == NO_THUMBNAIL
        text = joinpath(dir, "notes.txt")
        write(text, "hi")
        @test thumbnail(cache, text, 64) === NO_THUMBNAIL
        @test thumbnail(cache, dir, 64) === NO_THUMBNAIL
    end

    @testset "3D models come from the browser" begin
        mesh = joinpath(dir, "part.stl")
        write(mesh, "solid x\nendsolid x\n")
        @test thumbnail(cache, mesh, 128) === BROWSER_THUMBNAIL
        io = IOBuffer()
        PNGFiles.save(io, [RGBA{N0f8}(0, 1, 0, 1) for _ in 1:8, _ in 1:8])
        png = take!(io)
        rendered = Thumbnail("image/png", png)
        store_thumbnail!(cache, mesh, 128, rendered)
        @test thumbnail(ThumbnailCache(cache.dir), mesh, 100).data == png
        # One it couldn't render is remembered with the reason.
        other = joinpath(dir, "bad.obj")
        write(other, "nonsense")
        store_thumbnail!(cache, other, 128, NO_THUMBNAIL; reason = "no geometry")
        @test thumbnail(ThumbnailCache(cache.dir), other, 128) == NO_THUMBNAIL
        @test_throws ArgumentError store_thumbnail!(cache, mesh, 128, Thumbnail("text/html", UInt8[1]))
    end
end

# The first folder a process shows: its thumbnails are the first use of the picture
# libraries, on several threads at once.
@testset "the first thumbnails of a process" begin
    dir = mktempdir()
    files = [joinpath(dir, "$i.$ext") for i in 1:4 for ext in ("png", "jpg")]
    for f in files
        endswith(f, "png") ? PNGFiles.save(f, gradient(30, 40)) : write(f, JpegTurbo.jpeg_encode(gradient(30, 40)))
    end
    script = joinpath(dir, "first.jl")
    write(script, """
        using BonitoFiles
        cache = BonitoFiles.ThumbnailCache(popfirst!(ARGS))
        tasks = [Threads.@spawn BonitoFiles.thumbnail(cache, f, 96) for f in ARGS]
        println(count(t -> !isempty(fetch(t).data), tasks))
        """)
    for run in 1:3
        cmd = `$(Base.julia_cmd()) --startup-file=no --threads=4 --project=$(Base.active_project()) $script $(joinpath(dir, "cache $run")) $files`
        @test readchomp(cmd) == string(length(files))
    end
end
