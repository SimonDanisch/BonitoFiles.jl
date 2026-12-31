# The screenshots in the README and these docs, taken while the docs build: an
# explorer on a demo folder, driven by Kuroko in a headless Electron. They are
# not in the repository; CI publishes them with the docs.
using BonitoFiles, Bonito, Kuroko, Pkg
using BonitoFiles: FreedesktopTrash
import FFMPEG_jll
import Sockets

# Pictures, 3D models and tables from Makie's assets, and a few files made here.
function demo_folder(root)
    assets = Pkg.Artifacts.ensure_artifact_installed("MakieAssets", joinpath(@__DIR__, "Artifacts.toml"))
    function place(from, to...)
        dest = joinpath(root, to...)
        mkpath(dirname(dest))
        cp(from, dest; force = true)
    end
    for f in ("earth.png", "moon.png")
        place(joinpath(assets, f), "Pictures", "planets", f)
    end
    for f in ("doge.png", "cow.png", "logo.png", "diffusemap.png", "icon_transparent.svg", "sunflowers_1k.hdr")
        place(joinpath(assets, f), "Pictures", f)
    end
    for (from, to) in ("sp_luk.JPG" => "arch.jpg", "vrata_kr.JPG" => "door.jpg", "reljef.JPG" => "relief.jpg")
        place(joinpath(assets, "sponza", from), "Pictures", to)
    end
    for f in ("brain.stl", "cat.obj", "matball_outer.obj")
        place(joinpath(assets, f), "Models", f)
    end
    for f in filter(startswith("lego_figure_"), readdir(assets))
        place(joinpath(assets, f), "Models", "lego figure", f)
    end
    place(joinpath(assets, "volcano.csv"), "Data", "volcano.csv")
    place(joinpath(assets, "airportlocations.csv"), "Data", "airports.csv")
    place(joinpath(assets, "DanischKrumbiegel2021.bibtex"), "Data", "makie.bib")
    write_pdf(joinpath(root, "Data", "report.pdf"))
    for f in ("explorer.jl", "thumbnails.jl")
        place(pkgdir(BonitoFiles, "src", f), "Code", f)
    end
    place(pkgdir(BonitoFiles, "assets", "meshview.js"), "Code", "meshview.js")
    mkpath(joinpath(root, "Videos"))
    video = joinpath(root, "Videos", "test card.mp4")
    run(`$(FFMPEG_jll.ffmpeg()) -v error -y -f lavfi -i testsrc2=duration=5:size=640x360:rate=25 -pix_fmt yuv420p $video`)
    write(joinpath(root, "README.md"), """
        # Demo folder

        What **BonitoFiles** shows a preview of:

        - pictures (`png`, `jpg`, `svg`, `hdr`, ...)
        - 3D models (`stl`, `obj`, `ply`, `glb`, ...)
        - tables, code, PDFs, videos

        | Kind   | Thumbnails made by |
        |--------|--------------------|
        | images | JpegTurbo, PNGFiles, ffmpeg |
        | PDFs   | pdftoppm |
        | 3D     | the browser's GPU |
        """)
    return root
end

# A one-page PDF with a title, a line of text and a bar chart.
function write_pdf(path)
    colors = [(0.2, 0.4, 0.8), (0.9, 0.5, 0.1), (0.2, 0.7, 0.4), (0.8, 0.2, 0.3), (0.5, 0.3, 0.7), (0.1, 0.6, 0.7)]
    bars = join(["$r $g $b rg $(80 + 70i) 300 50 $h re f"
                 for (i, (h, (r, g, b))) in enumerate(zip([120, 260, 180, 330, 220, 290], colors))], "\n")
    stream = """
        BT /F1 28 Tf 80 760 Td (Quarterly report) Tj ET
        BT /F1 12 Tf 80 730 Td (Six numbers, six bars.) Tj ET
        0.3 g 80 290 430 1 re f
        $bars"""
    objects = ["<< /Type /Catalog /Pages 2 0 R >>",
               "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
               "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
               "<< /Length $(sizeof(stream)) >>\nstream\n$stream\nendstream",
               "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"]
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
end

function free_port()
    port, socket = Sockets.listenany(Sockets.localhost, 9300)
    close(socket)
    return Int(port)
end

cell(tab, name) = tab[".bf-cell:not([hidden]) .bf-label" => Regex("^" * replace(name, r"([.()*+?\[\]])" => s"\\\1") * "\$")]

function color_scheme(tab, scheme)
    cdp(tab, "Emulation.setEmulatedMedia",
        Dict("features" => [Dict("name" => "prefers-color-scheme", "value" => scheme)]))
end

function go(tab, path)
    focus(tab[".bf-path-input"])
    press(tab, "Control+a")
    type_text(tab, path; human = false)
    press(tab, "Enter")
    wait_for(tab, "document.querySelector('.bf-path-input').value === $(repr(path)) && document.querySelector('.bf-cell:not([hidden])') !== null")
    focus(tab[".bf-scroller"])
end

function select(tab, name; preview = "")
    click(cell(tab, name); human = false)
    wait_for(tab, "document.querySelector('.bf-pv-name')?.textContent === $(repr(name))"; timeout = 20)
    isempty(preview) || wait_for(tab, preview; timeout = 30)
end

# Every file on screen has its thumbnail, and every picture is loaded.
function wait_for_thumbnails(tab)
    wait_for(tab, """[...document.querySelectorAll('.bf-cell:not([hidden])')]
        .filter(c => !c.querySelector('.bf-kind-0'))
        .every(c => c.querySelector('.bf-icon').classList.contains('bf-has-thumb') && c.querySelector('.bf-icon img').complete)
        && [...document.querySelectorAll('.bf-pv-image')].every(i => i.complete)"""; timeout = 60)
end

"""
    screenshots(out; root = joinpath(mktempdir(), "Files"))

Make the demo folder in `root` and write the screenshots to `out`.
"""
function screenshots(out; root = joinpath(mktempdir(), "Files"))
    demo_folder(root)
    mkpath(out)
    state = mktempdir()
    context = FilesContext(; cache = joinpath(state, "cache"), state = joinpath(state, "state.json"),
                           trash = FreedesktopTrash(joinpath(state, "trash")))
    port = free_port()
    server = Bonito.Server(explorer(root; context), "127.0.0.1", port)
    try
        launch(Electron(); headless = true) do browser
            new_tab(browser; url = "http://127.0.0.1:$port/", viewport = (1400, 860)) do tab
                color_scheme(tab, "dark")
                wait_for(tab, "document.querySelector('.bf-cell') !== null"; timeout = 60)
                shot(name) = write(joinpath(out, name * ".png"), screenshot(tab))

                # Some history for "Most used", and two favorites.
                for dir in ("Pictures", "Models", "Data", "Pictures", "Code", "Pictures/planets", "Models/lego figure", "")
                    go(tab, rstrip(joinpath(root, dir), '/'))
                end
                for name in ("Pictures", "Models")
                    drag(tab, cell(tab, name), tab[".bf-side-head[data-group=favorites]"])
                    wait_for(tab, "[...document.querySelectorAll('.bf-side-item[data-group=favorites] .bf-side-name')].some(n => n.textContent === $(repr(name)))")
                end

                select(tab, "README.md"; preview = "document.querySelector('.bf-pv-markdown table') !== null")
                shot("list")

                go(tab, joinpath(root, "Pictures"))
                press(tab, "Control+Shift+2")
                select(tab, "relief.jpg"; preview = "document.querySelector('.bf-pv-image')?.naturalWidth > 0")
                wait_for_thumbnails(tab)
                shot("mosaic")

                go(tab, joinpath(root, "Models"))
                select(tab, "brain.stl"; preview = "document.querySelector('.bf-mesh-status')?.textContent.includes('triangles')")
                wait_for_thumbnails(tab)    # 3D: rendered by the browser, on its GPU
                shot("models")

                color_scheme(tab, "light")
                go(tab, joinpath(root, "Models", "lego figure"))
                select(tab, "lego_figure_head.stl"; preview = "document.querySelector('.bf-mesh-status')?.textContent.includes('triangles')")
                wait_for_thumbnails(tab)
                shot("light")
                color_scheme(tab, "dark")
                press(tab, "Control+Shift+6")

                go(tab, joinpath(root, "Code"))
                select(tab, "explorer.jl"; preview = "document.querySelector('.bf-pv-code .hljs-keyword') !== null")
                shot("code")

                go(tab, root)
                press(tab, "Control+f")
                type_text(tab, "\\.(stl|obj)\$"; human = false)
                wait_for(tab, "document.querySelector('.bf-banner')?.textContent.includes('matches')"; timeout = 30)
                select(tab, "cat.obj"; preview = "document.querySelector('.bf-mesh-status')?.textContent.includes('triangles')")
                shot("search")
                press(tab, "Escape")

                go(tab, root)
                press(tab, "Control+l")
                press(tab, "End")
                type_text(tab, "/Models/"; human = false)
                wait_for(tab, "document.querySelectorAll('.bf-complete-item').length > 1")
                press(tab, "ArrowDown")
                shot("pathbar")
                press(tab, "Escape")
            end
        end
    finally
        close(server)
    end
    return out
end
