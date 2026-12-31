# The explorer as a user drives it: served by Bonito, opened in a headless
# Electron by Kuroko, with mouse and keyboard input, and checked on the page
# and on the disk.
using BonitoFiles, Bonito, Kuroko, Test
using BonitoFiles: FreedesktopTrash, JpegTurbo, ColorTypes, FixedPointNumbers
import Sockets

function make_browser_tree(root)
    mkpath(joinpath(root, "folder a"))
    mkpath(joinpath(root, "folder b"))
    write(joinpath(root, "folder a", "inner.txt"), "inside")
    write(joinpath(root, "data.csv"), "name,value\nx,1\ny,2\n")
    write(joinpath(root, "notes.md"), "# Notes\n\nSome *text*.\n")
    write(joinpath(root, "script.jl"), "f(x) = 2x\n")
    rgb = [ColorTypes.RGB{FixedPointNumbers.N0f8}(y / 300, x / 400, 0.3) for y in 1:300, x in 1:400]
    write(joinpath(root, "photo.jpg"), JpegTurbo.jpeg_encode(rgb))
    return root
end

function free_port()
    port, socket = Sockets.listenany(Sockets.localhost, 9100)
    close(socket)
    return Int(port)
end

# Whether `f()` becomes true within `timeout` seconds.
function eventually(f; timeout = 10)
    deadline = time() + timeout
    while !f()
        time() > deadline && return false
        sleep(0.05)
    end
    return true
end

const SEPARATOR = Base.Filesystem.path_separator

labels(t) = inner_texts(t[".bf-cell:not([hidden]) .bf-label"])
selected(t) = inner_texts(t[".bf-cell.bf-selected:not([hidden]) .bf-label"])
current(t) = input_value(t[".bf-path-input"])
cell(t, name) = t[".bf-cell:not([hidden]) .bf-label" => Regex("^" * replace(name, r"([.()*+?\[\]])" => s"\\\1") * "\$")]
has_class(t, selector, class) = evaluate(t, "!!document.querySelector($(repr(selector)))?.classList.contains($(repr(class)))")

function pick(t, name; modifier = nothing)
    modifier === nothing || key_down(t, modifier)
    click(cell(t, name); human = false)
    modifier === nothing || key_up(t, modifier)
end

function open_item(t, name)
    click(cell(t, name); count = 2, human = false)
end

@testset "the layout an explorer starts with" begin
    using BonitoFiles: starting_view
    dir = mktempdir()
    foreach(n -> touch(joinpath(dir, n)), ("a.png", "b.mp4", "notes.txt", ".hidden", ".other"))
    mkdir(joinpath(dir, "folder"))
    @test starting_view(dir, :contents) == Dict("layout" => "grid")      # two of three files
    touch(joinpath(dir, "data.csv"))
    @test starting_view(dir, :contents) == Dict("layout" => "list")
    @test starting_view(dir, :mosaic) == Dict("layout" => "grid")
    @test isempty(starting_view(dir, :last))
    @test_throws ArgumentError explorer(dir; layout = :tiles)
end

# The page's rules for both kinds of paths, whatever machine this is.
function check_browser_paths(t)
    paths(separator, call) = evaluate(t, """(async () => {
        const url = performance.getEntriesByType('resource').map(r => r.name).find(n => n.includes('explorer'));
        const p = new (await import(url)).Paths($(repr(separator)));
        return $call; })()""")
    @test paths("/", "[p.join('/', 'a'), p.join('/a', 'b'), p.dir('/a/b'), p.dir('/a'), p.base('/a/b'), p.base('/')]") ==
          ["/a", "/a/b", "/a", "/", "b", "/"]
    @test paths("/", "[p.relative('/a', '/a'), p.relative('/a/b/c', '/a'), p.relative('/a', '/')]") == [".", "b/c", "a"]
    @test paths("\\", raw"[p.join('/', 'C:'), p.join('C:\\', 'a'), p.join('C:\\a', 'b')]") == ["C:\\", "C:\\a", "C:\\a\\b"]
    @test paths("\\", raw"[p.dir('C:\\a\\b'), p.dir('C:\\a'), p.dir('C:\\')]") == ["C:\\a", "C:\\", "/"]
    @test paths("\\", raw"[p.base('C:\\a'), p.base('C:\\'), p.base('/')]") == ["a", "C:", "This PC"]
    @test paths("\\", raw"[p.relative('C:\\a', 'C:\\'), p.relative('C:\\a', '/'), p.relative('C:\\a\\b\\c', 'C:\\a')]") ==
          ["a", "C:\\a", "b\\c"]
end

# Windows: `explorer("/")` is all drives, and the drives themselves stay as they are.
function check_drives(browser, ctx)
    port = free_port()
    server = Bonito.Server(explorer("/"; context = ctx), "127.0.0.1", port)
    try
        new_tab(browser; url = "http://127.0.0.1:$port/", viewport = (1300, 800)) do t
            @test eventually(() -> "C:" in labels(t); timeout = 30)
            @test current(t) == "/"
            pick(t, "C:")
            press(t, "Delete")
            @test eventually(() -> isvisible(t[".bf-error"]))
            @test occursin("C: can't be moved, renamed or deleted", inner_text(t[".bf-error"]))
            open_item(t, "C:")
            # Only the rows in view are in the page: "Windows" can be further down.
            @test eventually(() -> current(t) == "C:\\" && !isempty(labels(t)) && labels(t) ⊆ readdir("C:\\"))
            press(t, "Alt+ArrowUp")
            @test eventually(() -> current(t) == "/" && selected(t) == ["C:"])
            # As one types it: any case, any slash.
            press(t, "Control+l")
            press(t, "Control+a")
            type_text(t, "c:/windows/system32"; human = false)
            press(t, "Enter")
            @test eventually(() -> lowercase(current(t)) == "c:\\windows\\system32" && startswith(current(t), "C:\\Windows"); timeout = 30)
        end
    finally
        close(server)
    end
end

@testset "explorer in a browser" begin
    base = mktempdir()
    root = make_browser_tree(joinpath(base, "tree"))
    trash = FreedesktopTrash(joinpath(base, "Trash"))
    ctx = FilesContext(; cache = joinpath(base, "cache"), state = joinpath(base, "state.json"), trash)
    port = free_port()
    server = Bonito.Server(explorer(root; context = ctx), "127.0.0.1", port)
    entries = ["folder a", "folder b", "data.csv", "notes.md", "photo.jpg", "script.jl"]
    at(names...) = joinpath(root, names...)
    try
        launch(Electron(); headless = true) do browser
            new_tab(browser; url = "http://127.0.0.1:$port/", viewport = (1300, 800)) do t
                @testset "listing" begin
                    @test eventually(() -> labels(t) == entries; timeout = 30)
                    @test current(t) == root
                    @test inner_text(t[".bf-status-count"]) == "6 items"
                end

                @testset "navigation" begin
                    open_item(t, "folder a")
                    @test eventually(() -> current(t) == at("folder a") && labels(t) == ["inner.txt"])
                    press(t, "Alt+ArrowUp")
                    @test eventually(() -> current(t) == root && labels(t) == entries)
                    press(t, "Alt+ArrowLeft")
                    @test eventually(() -> current(t) == at("folder a"))
                    press(t, "Alt+ArrowRight")
                    @test eventually(() -> current(t) == root)
                    pick(t, "folder b")
                    press(t, "Enter")
                    @test eventually(() -> current(t) == at("folder b") && isempty(labels(t)))
                    press(t, "Backspace")
                    @test eventually(() -> current(t) == root && labels(t) == entries)
                end

                @testset "path bar" begin
                    press(t, "Control+l")
                    @test evaluate(t, "document.activeElement === document.querySelector('.bf-path-input')")
                    press(t, "End")
                    type_text(t, SEPARATOR * "fol"; human = false)
                    @test eventually(() -> inner_texts(t[".bf-complete-item"]) == ["folder a", "folder b"])
                    press(t, "Tab")
                    @test eventually(() -> current(t) == at("folder a") * SEPARATOR)
                    press(t, "Enter")
                    @test eventually(() -> labels(t) == ["inner.txt"])
                    # A path typed whole, the way one pastes it.
                    press(t, "Control+l")
                    press(t, "Control+a")
                    type_text(t, root; human = false)
                    press(t, "Enter")
                    @test eventually(() -> labels(t) == entries)
                    # A path that isn't there: an error card, and the folder stays.
                    press(t, "Control+l")
                    press(t, "Control+a")
                    type_text(t, at("nowhere"); human = false)
                    press(t, "Enter")
                    @test eventually(() -> isvisible(t[".bf-error"]))
                    @test occursin("nowhere", inner_text(t[".bf-error"]))
                    @test labels(t) == entries
                    click(t[".bf-error button"]; human = false)
                    @test eventually(() -> isempty(t[".bf-error"]))
                    press(t, "Control+l")
                    press(t, "Escape")
                    press(t, "Escape")
                    @test eventually(() -> current(t) == root)
                end

                @testset "selection" begin
                    pick(t, "data.csv")
                    pick(t, "photo.jpg"; modifier = "Shift")
                    @test selected(t) == ["data.csv", "notes.md", "photo.jpg"]
                    pick(t, "notes.md"; modifier = "Control")
                    @test selected(t) == ["data.csv", "photo.jpg"]
                    pick(t, "data.csv")
                    press(t, "Shift+ArrowDown")
                    press(t, "Shift+ArrowDown")
                    @test selected(t) == ["data.csv", "notes.md", "photo.jpg"]
                    press(t, "Shift+ArrowUp")
                    @test selected(t) == ["data.csv", "notes.md"]
                    press(t, "Control+a")
                    @test selected(t) == entries
                    @test occursin("6 items selected", inner_text(t[".bf-status-selection"]))
                    press(t, "Escape")
                    @test isempty(selected(t))
                    # Type-ahead, spaces included.
                    type_text(t, "folder b")
                    @test eventually(() -> selected(t) == ["folder b"])
                end

                @testset "preview" begin
                    pick(t, "notes.md")
                    @test eventually(() -> inner_text(t[".bf-pv-markdown h1"]) == "Notes")
                    pick(t, "data.csv")
                    @test eventually(() -> inner_texts(t[".bf-pv-table td"]) == ["x", "1", "y", "2"])
                    pick(t, "script.jl")
                    @test eventually(() -> occursin("f(x) = 2x", something(inner_text(t[".bf-pv-code"]), "")))
                    pick(t, "photo.jpg")
                    @test eventually(() -> evaluate(t, "document.querySelector('.bf-pv-image')?.naturalWidth") == 400)
                end

                @testset "rename" begin
                    pick(t, "notes.md")
                    press(t, "F2")
                    @test eventually(() -> evaluate(t, "document.activeElement?.className") == "bf-rename")
                    # The name without its extension is selected, as in Windows.
                    @test evaluate(t, "[document.activeElement.selectionStart, document.activeElement.selectionEnd]") == [0, 5]
                    type_text(t, "todo")
                    press(t, "Enter")
                    @test eventually(() -> isfile(at("todo.md")) && "todo.md" in labels(t))
                    @test !ispath(at("notes.md"))
                    press(t, "Control+z")
                    @test eventually(() -> isfile(at("notes.md")) && "notes.md" in labels(t))
                    press(t, "Control+y")
                    @test eventually(() -> isfile(at("todo.md")))
                    press(t, "Control+z")
                    @test eventually(() -> isfile(at("notes.md")))
                end

                @testset "new folder" begin
                    press(t, "Control+Shift+N")
                    @test eventually(() -> evaluate(t, "document.activeElement?.className") == "bf-rename")
                    type_text(t, "made")
                    press(t, "Enter")
                    @test eventually(() -> isdir(at("made")) && "made" in labels(t))
                    @test !ispath(at("New folder"))
                    press(t, "Control+z")    # the rename
                    press(t, "Control+z")    # the new folder
                    @test eventually(() -> !ispath(at("made")) && !ispath(at("New folder")))
                    @test eventually(() -> labels(t) == entries)
                end

                @testset "delete to the trash and back" begin
                    pick(t, "data.csv")
                    press(t, "Delete")
                    @test eventually(() -> !ispath(at("data.csv")) && !("data.csv" in labels(t)))
                    @test isfile(joinpath(base, "Trash", "files", "data.csv"))
                    press(t, "Control+z")
                    @test eventually(() -> isfile(at("data.csv")) && "data.csv" in labels(t))
                    @test !ispath(joinpath(base, "Trash", "files", "data.csv"))
                end

                @testset "delete for good asks first" begin
                    write(at("scrap.txt"), "x")
                    @test eventually(() -> "scrap.txt" in labels(t))
                    pick(t, "scrap.txt")
                    press(t, "Shift+Delete")
                    @test eventually(() -> isvisible(t[".bf-dialog-title" => "Delete"]))
                    click(t["button" => r"^Cancel$"]; human = false)
                    @test eventually(() -> !isvisible(t[".bf-dialog-title"]))
                    @test isfile(at("scrap.txt"))
                    pick(t, "scrap.txt")
                    press(t, "Shift+Delete")
                    @test eventually(() -> isvisible(t["button" => r"^Delete$"]))
                    click(t["button" => r"^Delete$"]; human = false)
                    @test eventually(() -> !ispath(at("scrap.txt")) && labels(t) == entries)
                    @test !ispath(joinpath(base, "Trash", "files", "scrap.txt"))
                end

                @testset "opening a file" begin
                    open_item(t, "script.jl")
                    @test eventually(() -> has_class(t, ".bf-root", "bf-maximized"))
                    press(t, "Escape")
                    @test eventually(() -> !has_class(t, ".bf-root", "bf-maximized"))
                    # A page around the explorer takes over the kinds it opens itself.
                    evaluate(t, """(() => { window.opened = [];
                        window.takeText = e => { window.opened.push(e.detail);
                                                 if (e.detail.kind === 'text') e.preventDefault(); };
                        document.addEventListener('bonitofiles:open', window.takeText); return true; })()""")
                    open_item(t, "script.jl")
                    @test eventually(() -> evaluate(t, "window.opened.length") == 1)
                    @test evaluate(t, "window.opened[0].path + ' ' + window.opened[0].kind") == at("script.jl") * " text"
                    @test !has_class(t, ".bf-root", "bf-maximized")
                    open_item(t, "photo.jpg")
                    @test eventually(() -> has_class(t, ".bf-root", "bf-maximized"))
                    @test evaluate(t, "window.opened[1].kind") == "image"
                    press(t, "Escape")
                    evaluate(t, "document.removeEventListener('bonitofiles:open', window.takeText); true")
                end

                @testset "copy and paste" begin
                    pick(t, "data.csv")
                    press(t, "Control+c")
                    open_item(t, "folder b")
                    @test eventually(() -> current(t) == at("folder b"))
                    press(t, "Control+v")
                    @test eventually(() -> labels(t) == ["data.csv"])
                    @test read(at("folder b", "data.csv")) == read(at("data.csv"))
                    # Again: the name is taken, the dialog asks.
                    press(t, "Control+v")
                    @test eventually(() -> isvisible(t["button" => r"^Keep both$"]))
                    click(t["button" => r"^Keep both$"]; human = false)
                    @test eventually(() -> labels(t) == ["data (2).csv", "data.csv"])
                    press(t, "Control+v")
                    @test eventually(() -> isvisible(t["button" => r"^Skip these$"]))
                    click(t["button" => r"^Skip these$"]; human = false)
                    @test eventually(() -> !isvisible(t[".bf-dialog-title"]))
                    @test readdir(at("folder b")) == ["data (2).csv", "data.csv"]
                    # Into the folder the copy came from: a "- Copy".
                    press(t, "Backspace")
                    @test eventually(() -> current(t) == root)
                    press(t, "Control+v")
                    @test eventually(() -> isfile(at("data - Copy.csv")))
                    press(t, "Control+z")
                    @test eventually(() -> !ispath(at("data - Copy.csv")) && labels(t) == entries)
                end

                @testset "cut and paste" begin
                    pick(t, "script.jl")
                    press(t, "Control+x")
                    @test eventually(() -> has_class(t, ".bf-cell.bf-selected", "bf-cut"))
                    open_item(t, "folder a")
                    @test eventually(() -> current(t) == at("folder a"))
                    press(t, "Control+v")
                    @test eventually(() -> isfile(at("folder a", "script.jl")) && !ispath(at("script.jl")))
                    press(t, "Control+z")
                    @test eventually(() -> isfile(at("script.jl")) && !ispath(at("folder a", "script.jl")))
                    press(t, "Backspace")
                    @test eventually(() -> labels(t) == entries)
                end

                @testset "drag and drop" begin
                    drag(t, cell(t, "script.jl"), cell(t, "folder a"))
                    @test eventually(() -> isfile(at("folder a", "script.jl")) && !("script.jl" in labels(t)))
                    press(t, "Control+z")
                    @test eventually(() -> isfile(at("script.jl")) && labels(t) == entries)
                    # With Control held, a copy.
                    key_down(t, "Control")
                    drag(t, cell(t, "notes.md"), cell(t, "folder b"))
                    key_up(t, "Control")
                    @test eventually(() -> isfile(at("folder b", "notes.md")) && isfile(at("notes.md")))
                    press(t, "Control+z")
                    @test eventually(() -> !ispath(at("folder b", "notes.md")))
                end

                @testset "files dropped from outside" begin
                    outside = mkpath(joinpath(base, "outside"))
                    data = rand(UInt8, 3_500_000)
                    write(joinpath(outside, "big.bin"), data)
                    write(joinpath(outside, "hello.txt"), "hello")
                    drop_files(t, t[".bf-scroller"], [joinpath(outside, "big.bin"), joinpath(outside, "hello.txt")])
                    @test eventually(() -> isfile(at("big.bin")) && isfile(at("hello.txt")); timeout = 30)
                    @test read(at("big.bin")) == data
                    # One drop is one undo step, and its files are selected.
                    @test eventually(() -> selected(t) == ["big.bin", "hello.txt"])
                    drop_files(t, t[".bf-scroller"], [joinpath(outside, "hello.txt")])
                    @test eventually(() -> isfile(at("hello (2).txt")) && selected(t) == ["hello (2).txt"])
                    press(t, "Control+z")
                    @test eventually(() -> !ispath(at("hello (2).txt")))
                    @test isfile(at("hello.txt"))
                    press(t, "Control+z")
                    @test eventually(() -> !ispath(at("big.bin")) && !ispath(at("hello.txt")) && labels(t) == entries)
                    # Nothing half written is left behind.
                    @test !any(startswith("."), readdir(root))
                end

                @testset "changes on the disk show" begin
                    write(at("from outside.txt"), "new")
                    @test eventually(() -> "from outside.txt" in labels(t))
                    rm(at("from outside.txt"))
                    @test eventually(() -> labels(t) == entries)
                end

                @testset "search" begin
                    press(t, "Control+f")
                    type_text(t, "^n.*md\$"; human = false)
                    @test eventually(() -> labels(t) == ["notes.md"]; timeout = 20)
                    @test has_class(t, ".bf-root", "bf-searching")
                    # Smart case: an upper case letter makes it case sensitive.
                    press(t, "Control+a")
                    type_text(t, "TXT"; human = false)
                    @test eventually(() -> isempty(labels(t)) && inner_text(t[".bf-empty"]) == "No matches")
                    press(t, "Control+a")
                    type_text(t, "txt"; human = false)
                    @test eventually(() -> labels(t) == ["inner.txt"])
                    # A '/' searches whole paths.
                    press(t, "Control+a")
                    type_text(t, "a/inn"; human = false)
                    @test eventually(() -> labels(t) == ["inner.txt"])
                    press(t, "Control+a")
                    type_text(t, "b/inn"; human = false)
                    @test eventually(() -> isempty(labels(t)))
                    press(t, "Control+a")
                    type_text(t, "("; human = false)
                    @test eventually(() -> has_class(t, ".bf-banner", "bf-banner-error"))
                    press(t, "Escape")
                    @test eventually(() -> !has_class(t, ".bf-root", "bf-searching") && labels(t) == entries)
                end

                @testset "mosaic with thumbnails" begin
                    focus(t[".bf-scroller"])
                    press(t, "Control+Shift+2")
                    @test eventually(() -> has_class(t, ".bf-root", "bf-layout-grid"))
                    photo = ".bf-cell[data-path=$(repr(at("photo.jpg")))]"
                    @test eventually(() -> has_class(t, photo * " .bf-icon", "bf-has-thumb"); timeout = 20)
                    @test evaluate(t, "document.querySelector($(repr(photo * " .bf-icon img"))).naturalWidth") > 0
                    @test !isempty(readdir(joinpath(base, "cache", "thumbnails")))
                    # Reordered, the cells are reused for other items: only the photo has a picture.
                    with_thumbnail() = evaluate(t, "[...document.querySelectorAll('.bf-cell:not([hidden]) .bf-icon.bf-has-thumb')].map(i => i.closest('.bf-cell').dataset.path)")
                    @test with_thumbnail() == [at("photo.jpg")]
                    click(t[".bf-tool[data-action=sort_menu]"]; human = false)
                    click(t[".bf-sort-menu [data-order=desc]"]; human = false)
                    @test eventually(() -> labels(t)[3] == "script.jl")
                    @test with_thumbnail() == [at("photo.jpg")]
                    click(t[".bf-tool[data-action=sort_menu]"]; human = false)
                    click(t[".bf-sort-menu [data-order=asc]"]; human = false)
                    @test eventually(() -> labels(t) == entries)
                    @test with_thumbnail() == [at("photo.jpg")]
                    # The icon size is the mosaic's own.
                    w = bounding_box(t[photo]).width
                    press(t, "Control+Shift+6")
                    @test eventually(() -> has_class(t, ".bf-root", "bf-layout-list"))
                    press(t, "Control+Shift+2")
                    @test eventually(() -> bounding_box(t[photo]).width == w)
                    press(t, "Control+Shift+6")
                end

                @testset "context menu" begin
                    click(cell(t, "data.csv"); button = :right, human = false)
                    @test eventually(() -> isvisible(t[".bf-context.bf-open"]))
                    @test "Rename" in inner_texts(t[".bf-context.bf-open .bw-menu-item > span:first-child"])
                    click(t[".bf-context.bf-open .bw-menu-item" => r"^Properties"]; human = false)
                    @test eventually(() -> isvisible(t[".bf-props"]))
                    press(t, "Escape")
                    @test eventually(() -> !isvisible(t[".bf-props"]))
                end

                @testset "favorites" begin
                    drag(t, cell(t, "folder a"), t[".bf-side-head[data-group=favorites]"])
                    @test eventually(() -> at("folder a") in ctx.user.favorites)
                    item = t[".bf-side-item[data-group=favorites] .bf-side-name" => "folder a"]
                    @test eventually(() -> isvisible(item))
                    click(item; human = false)
                    @test eventually(() -> current(t) == at("folder a"))
                    @test occursin("folder a", read(joinpath(base, "state.json"), String))
                end

                @testset "each tab goes its own way" begin
                    new_tab(browser; url = "http://127.0.0.1:$port/", viewport = (1300, 800)) do t2
                        # A new tab starts where the last one was, with its history.
                        @test eventually(() -> current(t2) == at("folder a"); timeout = 30)
                        focus(t2[".bf-scroller"])
                        press(t2, "Alt+ArrowUp")
                        @test eventually(() -> current(t2) == root)
                        open_item(t2, "folder b")
                        @test eventually(() -> current(t2) == at("folder b"))
                        # The first tab is still in its folder, and refreshes that one.
                        focus(t[".bf-scroller"])
                        press(t, "F5")
                        sleep(0.5)
                        @test current(t) == at("folder a") && labels(t) == ["inner.txt"]
                        press(t2, "Alt+ArrowLeft")
                        @test eventually(() -> current(t2) == root)
                        press(t2, "Alt+ArrowLeft")
                        @test eventually(() -> current(t2) == at("folder a"))
                    end
                end

                @testset "in a small place the files come first" begin
                    new_tab(browser; url = "http://127.0.0.1:$port/", viewport = (420, 600)) do small
                        @test eventually(() -> !isempty(labels(small)); timeout = 30)
                        @test !isvisible(small[".bf-sidebar"]) && !isvisible(small[".bf-preview"])
                        width = evaluate(small, "document.querySelector('.bf-cell:not([hidden]) .bf-col-name').getBoundingClientRect().width")
                        @test width > 200
                        # Opened, a file still takes the whole place.
                        open_item(small, first(filter(contains('.'), labels(small))))
                        @test eventually(() -> isvisible(small[".bf-preview"]))
                    end
                end

                @testset "paths of both kinds" check_browser_paths(t)
                Sys.iswindows() && @testset "drives" check_drives(browser, ctx)

                errors = filter(m -> m.level === :error, console_messages(t))
                @test isempty(errors)
                isempty(errors) || foreach(m -> @warn("browser console", m.text), errors)
            end
        end
    finally
        close(server)
    end
end
