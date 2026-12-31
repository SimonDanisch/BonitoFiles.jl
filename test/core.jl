# The explorer's Julia side, without a browser: listings, the trash, undoable
# operations, the index and its search.
using BonitoFiles, Test
using BonitoFiles: list_dir, FreedesktopTrash, trash!, restore!, History, undo!, redo!, undo_label, redo_label,
    rename_path, new_folder, paste_targets, copy_paths, move_paths, Progress, combine, free_name, clashes,
    build_index, search, entry_path, save, load_index, folder_entry, UserState, record_visit!, most_used,
    pin!, unpin!, move_pin!, load_user_state, kind_code, file_kind, ImageKind, FolderKind, FLAG_LINK,
    FLAG_BROKEN, FLAG_HIDDEN, cancel!, Cancelled, label, referenced_file, clean_path, within, base_name,
    parent_dir, join_path, names_below, is_top, spelled_on_disk, check_name, write_recycle_info, WindowsTrash

# A small tree: a/b/c.txt, a/img.png, notes.md, .hidden, a link and a broken link.
function make_tree(root)
    mkpath(joinpath(root, "a", "b"))
    write(joinpath(root, "a", "b", "c.txt"), "hello")
    write(joinpath(root, "a", "img.png"), rand(UInt8, 100))
    write(joinpath(root, "notes.md"), "# Notes\n")
    write(joinpath(root, ".hidden"), "")
    # On Windows junctions, which need no special rights.
    symlink(joinpath(root, "a"), joinpath(root, "link"); dir_target = true)
    symlink(joinpath(root, "nowhere"), joinpath(root, "broken"); dir_target = true)
    return root
end

@testset "paths" begin
    home = homedir()
    @test clean_path("~") == home && clean_path("~/") == home
    @test clean_path(joinpath(home, "a", "..", "b") * "/") == joinpath(home, "b")
    @test clean_path("/") == "/" && is_top("/")
    @test within("/", home) && within(home, home) && within(home, joinpath(home, "b"))
    @test !within(joinpath(home, "a"), joinpath(home, "ab")) && !within(joinpath(home, "a"), home)
    @test names_below(home, joinpath(home, "a", "b")) == ["a", "b"] && isempty(names_below(home, home))
    if Sys.iswindows()
        @test clean_path("c:") == clean_path("c:/") == clean_path("C:\\") == "C:\\"
        @test clean_path("c:/Users//x/../y/") == "C:\\Users\\y" && clean_path("\\") == "/"
        @test clean_path("\\\\server\\share\\") == "\\\\server\\share"
        @test is_top("C:\\") && is_top("\\\\server\\share") && !is_top("C:\\Users")
        @test parent_dir("C:\\Users") == "C:\\" && parent_dir("C:\\") == "/"
        @test (base_name("C:\\Users"), base_name("C:\\"), base_name("/")) == ("Users", "C:", "This PC")
        @test join_path("/", "C:") == "C:\\" && join_path("C:\\", "Users") == "C:\\Users"
        @test within("C:\\", "c:\\users") && within("C:\\Users", "c:\\users\\x") && !within("C:\\", "D:\\")
        @test names_below("/", "C:\\Users\\x") == ["C:", "Users", "x"] && names_below("C:\\", "C:\\Users") == ["Users"]
        # The computer's folder of drives.
        computer = list_dir("/")
        @test "C:" in computer.names && all(==(kind_code(FolderKind())), computer.kinds) && all(iszero, computer.flags)
    else
        @test parent_dir("/usr") == "/" && parent_dir("/") == "/"
        @test base_name("/usr/lib") == "lib" && base_name("/") == "/"
        @test names_below("/", "/usr/lib") == ["usr", "lib"]
    end
    dir = mktempdir()
    mkdir(joinpath(dir, "Mixed Case"))
    @test spelled_on_disk(joinpath(dir, "Mixed Case")) == joinpath(dir, "Mixed Case")
    # Only where the disk finds it in another case too.
    ispath(joinpath(dir, "mixed case")) && @test spelled_on_disk(joinpath(dir, "mixed case")) == joinpath(dir, "Mixed Case")
end

@testset "names" begin
    @test check_name("a b.txt") == "a b.txt"
    for bad in ("", " ", ".", "..", "a/b", "a\0b")
        @test_throws ArgumentError check_name(bad)
    end
    for name in ("a\\b", "a:b", "a?", "end.", "con", "NUL.txt", "a\nb")
        Sys.iswindows() ? (@test_throws ArgumentError check_name(name)) : (@test check_name(name) == name)
    end
end

@testset "listing" begin
    root = make_tree(mktempdir())
    l = list_dir(root)
    at(name) = findfirst(==(name), l.names)
    @test sort(l.names) == sort(["a", "notes.md", ".hidden", "link", "broken"])
    @test l.kinds[at("a")] == kind_code(FolderKind())
    @test l.kinds[at("link")] == kind_code(FolderKind()) && l.flags[at("link")] & FLAG_LINK != 0
    @test l.flags[at("broken")] & FLAG_BROKEN != 0
    @test l.flags[at(".hidden")] & FLAG_HIDDEN != 0
    @test l.sizes[at("notes.md")] == 8
    @test l.mtimes[at("notes.md")] ≈ mtime(joinpath(root, "notes.md"))
    @test file_kind("Photo.JPG") == ImageKind()
    # A big folder is listed by several tasks; the columns must line up.
    big = mktempdir()
    for i in 1:3000
        write(joinpath(big, "f$i.txt"), "x"^i)
    end
    lb = list_dir(big)
    @test length(lb) == 3000
    @test all(lb.sizes[i] == parse(Int, lb.names[i][2:end-4]) for i in 1:3000)
end

# Its paths are Linux ones.
Sys.iswindows() || @testset "trash" begin
    root = make_tree(mktempdir())
    t = FreedesktopTrash(joinpath(root, "Trash"))
    item = trash!(t, joinpath(root, "a"))
    @test !ispath(joinpath(root, "a"))
    @test isfile(joinpath(item.location, "b", "c.txt"))
    info = read(item.info, String)
    @test occursin("Path=" * replace(joinpath(root, "a"), " " => "%20"), info)
    @test occursin(r"DeletionDate=\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d", info)
    # The same name again gets a numbered place, and both come back.
    mkdir(joinpath(root, "a"))
    second = trash!(t, joinpath(root, "a"))
    @test basename(second.location) == "a.2"
    @test restore!(second) == joinpath(root, "a")
    @test_throws r"something else is there now" restore!(item)
    rm(joinpath(root, "a"))
    restore!(item)
    @test read(joinpath(root, "a", "b", "c.txt"), String) == "hello"
    @test !isfile(item.info)
    # Odd characters are percent-encoded in the info file.
    odd = joinpath(root, "ä b%.txt")
    write(odd, "")
    @test occursin("Path=" * root * "/%C3%A4%20b%25.txt", read(trash!(t, odd).info, String))
    # A broken link can be trashed too.
    @test !islink(joinpath(root, "broken")) || (trash!(t, joinpath(root, "broken")); !islink(joinpath(root, "broken")))
end

@testset "the record of a recycled item" begin
    io = IOBuffer()
    write_recycle_info(io, "C:\\ä b.txt", 5; deleted = 0)
    seekstart(io)
    @test read(io, Int64) == 2 && read(io, Int64) == 5
    @test read(io, Int64) == 116_444_736_000_000_000        # 1970, in 100 ns since 1601
    n = read(io, Int32)
    @test transcode(String, read!(io, Vector{UInt16}(undef, n))) == "C:\\ä b.txt\0" && eof(io)
end

# The real one: what Windows itself says is in it.
Sys.iswindows() && @testset "the recycle bin" begin
    recycled() = split(read(`powershell -NoProfile -Command "[Console]::OutputEncoding = [Text.Encoding]::UTF8; (New-Object -ComObject Shell.Application).NameSpace(10).Items() | ForEach-Object { \$_.ExtendedProperty('System.Recycle.DeletedFrom') + '|' + \$_.Name + '|' + \$_.Size }"`, String), r"\r?\n"; keepempty = false)
    root = make_tree(mktempdir())
    t = WindowsTrash()
    @test startswith(t.user, "S-1-")
    folder = joinpath(root, "ä folder")
    mv(joinpath(root, "a"), folder)
    items = [trash!(t, folder), trash!(t, joinpath(root, "notes.md"))]
    @test !ispath(folder) && !ispath(joinpath(root, "notes.md"))
    # Windows shows both, with where they were.
    shown = recycled()
    from = basename(root)
    @test any(l -> occursin(from, l) && occursin("|ä folder|", l), shown)
    @test any(l -> occursin(from, l) && occursin(r"\|notes(\.md)?\|8$", l), shown)
    foreach(restore!, items)
    @test read(joinpath(folder, "b", "c.txt"), String) == "hello" && isfile(joinpath(root, "notes.md"))
    @test !any(l -> occursin(from, l), recycled())
    @test !any(i -> ispath(i.location) || ispath(i.info), items)
end

@testset "undo and redo" begin
    root = make_tree(mktempdir())
    h = History(FreedesktopTrash(joinpath(root, "Trash")))
    @test undo!(h) === nothing && undo_label(h) === nothing

    # Rename, undo, redo.
    push!(h, rename_path(joinpath(root, "notes.md"), "todo.md"))
    @test isfile(joinpath(root, "todo.md")) && undo_label(h) == "rename"
    undo!(h)
    @test isfile(joinpath(root, "notes.md")) && !ispath(joinpath(root, "todo.md")) && redo_label(h) == "rename"
    redo!(h)
    @test isfile(joinpath(root, "todo.md"))
    @test_throws r"already an item called" rename_path(joinpath(root, "todo.md"), "a")
    @test_throws r"can't contain '/'" rename_path(joinpath(root, "todo.md"), "x/y")

    # New folder: "New folder", then "New folder (2)"; undo puts it in the trash.
    op = push!(h, new_folder(root))
    @test isdir(joinpath(root, "New folder"))
    push!(h, new_folder(root))
    @test isdir(joinpath(root, "New folder (2)"))
    undo!(h)
    @test !ispath(joinpath(root, "New folder (2)"))

    # Delete: to the trash and back.
    t = h.trash
    push!(h, BonitoFiles.Trashed([trash!(t, joinpath(root, "todo.md"))]))
    @test undo_label(h) == "delete 1 item"
    @test label(undo!(h)) == "delete 1 item"
    @test isfile(joinpath(root, "todo.md"))
    # Redo names what undo undid, not the restore undoing was.
    @test redo_label(h) == "delete 1 item"
    @test label(redo!(h)) == "delete 1 item"
    @test !ispath(joinpath(root, "todo.md"))

    # Copy into the same folder: Windows' "- Copy" names.
    src = joinpath(root, "a")
    p = Progress("Copying")
    push!(h, combine(copy_paths(t, paste_targets([src], root; copy = true, conflicts = :keep_both), p)))
    @test isfile(joinpath(root, "a - Copy", "b", "c.txt"))
    @test p.done == 105 && p.total == 105
    push!(h, combine(copy_paths(t, paste_targets([src], root; copy = true, conflicts = :keep_both), Progress("Copying"))))
    @test isdir(joinpath(root, "a - Copy (2)"))
    undo!(h)
    @test !ispath(joinpath(root, "a - Copy (2)"))

    # Move into another folder, replacing what is there; undo brings both back.
    dest = mkpath(joinpath(root, "dest"))
    write(joinpath(root, "notes.md"), "# Notes\n")
    write(joinpath(dest, "notes.md"), "old")
    @test clashes([joinpath(root, "notes.md")], dest) == ["notes.md"]
    push!(h, combine(move_paths(t, paste_targets([joinpath(root, "notes.md")], dest; copy = false, conflicts = :replace), Progress("Moving"))))
    @test read(joinpath(dest, "notes.md"), String) == "# Notes\n" && !ispath(joinpath(root, "notes.md"))
    undo!(h)
    @test read(joinpath(dest, "notes.md"), String) == "old" && isfile(joinpath(root, "notes.md"))
    # Skip leaves both; keep both numbers the newcomer.
    @test isempty(paste_targets([joinpath(root, "notes.md")], dest; copy = true, conflicts = :skip))
    @test last(only(paste_targets([joinpath(root, "notes.md")], dest; copy = true, conflicts = :keep_both))) == joinpath(dest, "notes (2).md")
    @test_throws r"into itself" paste_targets([src], joinpath(src, "b"); copy = false, conflicts = :skip)
    @test free_name(root, "notes.md"; copy = true) == "notes - Copy.md"

    # A cancelled copy keeps what it finished, and leaves no partial file.
    big = joinpath(root, "big.bin")
    write(big, zeros(UInt8, 3_000_000))
    p = Progress("Copying")
    cancel!(p)
    ops = copy_paths(t, paste_targets([big], dest; copy = true, conflicts = :keep_both), p)
    @test isempty(ops) && !ispath(joinpath(dest, "big.bin"))
end

@testset "index and search" begin
    root = make_tree(mktempdir())
    for i in 1:5000
        write(joinpath(root, "a", "b", "file$i.jl"), "")
    end
    # Names that end in, and are made of, characters of several bytes.
    write(joinpath(root, "a", "café"), "")
    write(joinpath(root, "a", "日本語.txt"), "")
    ix = build_index(root; skip = Set{String}())
    @test length(ix) == 5000 + 10
    @test last(search(ix, root, r"é$")) == 1 && last(search(ix, root, r"^日本")) == 1
    @test entry_path(ix, only(first(search(ix, root, r"é$")))) == joinpath(root, "a", "café")
    @test sort([entry_path(ix, i) for i in 1:length(ix) if ix.folders[i]]) == [joinpath(root, "a"), joinpath(root, "a", "b")]
    # Every subtree is the range after its folder.
    b = folder_entry(ix, joinpath(root, "a", "b"))
    @test all(startswith(entry_path(ix, i), joinpath(root, "a", "b", "")) for i in b+1:ix.ends[b])
    @test folder_entry(ix, joinpath(root, "nope")) === nothing && folder_entry(ix, root) == 0

    matches, total = search(ix, root, r"file4\d\d\d\.jl$")
    @test total == 1000 && length(matches) == 1000
    @test all(occursin(r"file4\d\d\d\.jl$", entry_path(ix, i)) for i in matches)
    matches, total = search(ix, root, r"file"; limit = 10)
    @test total == 5000 && length(matches) == 10
    # Path search sees the folders on the way.
    @test last(search(ix, root, r"a/b/c\.txt$"; paths = true)) == 1
    @test last(search(ix, root, r"a/b/c\.txt$")) == 0           # names only
    @test last(search(ix, joinpath(root, "a", "b"), r"^c\.txt$")) == 1
    @test last(search(ix, joinpath(root, "a", "b"), r"notes")) == 0   # outside the scope
    # A link is listed, not followed.
    @test last(search(ix, root, r"^link$")) == 1 && last(search(ix, root, r"c\.txt"; paths = true)) == 1

    file = save(ix, joinpath(mktempdir(), "index.bin"))
    loaded = load_index(file)
    @test loaded.names == ix.names && loaded.parents == ix.parents && loaded.ends == ix.ends &&
          loaded.folders == ix.folders && loaded.root == ix.root
end

@testset "favorites and most used" begin
    dirs = [mkpath(joinpath(mktempdir(), "d$i")) for i in 1:4]
    s = UserState(joinpath(mktempdir(), "state.json"))
    now = 1.0e9
    for (k, d) in enumerate(dirs), _ in 1:k
        record_visit!(s, d; now)
    end
    @test most_used(s; now) == reverse(dirs)
    # Old visits fade: three visits a month ago rank below one today.
    record_visit!(s, dirs[1]; now = now + 30 * 86400)
    @test first(most_used(s; now = now + 30 * 86400)) == dirs[1]
    pin!(s, dirs[2]); pin!(s, dirs[3]); pin!(s, dirs[2])
    @test s.favorites == [dirs[2], dirs[3]] && !(dirs[2] in most_used(s; now))
    move_pin!(s, dirs[3], 1)
    @test s.favorites == [dirs[3], dirs[2]]
    rm(dirs[4])
    @test !(dirs[4] in most_used(s; now))                 # a folder that is gone is not offered
    BonitoFiles.set_view!(s, "layout", "grid")
    save(s)
    s2 = load_user_state(s.file)
    @test s2.favorites == s.favorites && s2.view["layout"] == "grid" && keys(s2.visits) == keys(s.visits)
    unpin!(s2, dirs[3])
    @test s2.favorites == [dirs[2]]
    @test_throws r"no view setting" BonitoFiles.set_view!(s2, "bogus", 1)
end

@testset "two explorers save at the same time" begin
    s = UserState(joinpath(mktempdir(), "state.json"))
    @sync for i in 1:100
        Threads.@spawn (record_visit!(s, "/folder/$i"); save(s))
    end
    @test length(load_user_state(s.file).visits) == 100
    @test readdir(dirname(s.file)) == ["state.json"]
end

@testset "files a 3D model names" begin
    dir = mkpath(joinpath(mktempdir(), "model"))
    mkpath(joinpath(dir, "textures"))
    write(joinpath(dir, "textures", "sp_luk.JPG"), "")
    write(joinpath(dir, "Wall Map.png"), "")
    texture = joinpath(dir, "textures", "sp_luk.JPG")
    @test referenced_file(dir, "textures/sp_luk.JPG") == texture
    # Made on Windows: another case, backslashes, an escaped space.
    Sys.islinux() && @test referenced_file(dir, "TEXTURES/SP_LUK.jpg") === nothing
    @test samefile(referenced_file(dir, "textures/SP_LUK.jpg"), texture)
    @test samefile(referenced_file(dir, "textures\\SP_LUK.JPG"), texture)
    @test samefile(referenced_file(dir, "wall%20map.PNG"), joinpath(dir, "Wall Map.png"))
    @test referenced_file(dir, "missing.png") === nothing
end
