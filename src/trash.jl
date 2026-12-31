# Deleting is moving to the trash, where the desktop's own trash can shows it
# and an undo puts it back. Linux follows the freedesktop.org trash spec (the
# one KDE, GNOME and every file manager there share); macOS uses ~/.Trash;
# Windows has a recycle bin on every drive.
#
# A trash is always on the same filesystem as what goes in, so putting
# something in is a rename: instant for a folder of any size, and a file is
# never half moved.

abstract type Trash end

"""
    FreedesktopTrash(home = "~/.local/share/Trash")

The freedesktop.org trash: `home` for files on the same filesystem, a
`.Trash-<uid>` folder at the top of any other filesystem.
"""
struct FreedesktopTrash <: Trash
    home::String
end
FreedesktopTrash() = FreedesktopTrash(joinpath(get(ENV, "XDG_DATA_HOME", joinpath(homedir(), ".local", "share")), "Trash"))

"macOS: `~/.Trash`, and a `.Trashes/<uid>` folder on other volumes."
struct MacTrash <: Trash
    home::String
end
MacTrash() = MacTrash(joinpath(homedir(), ".Trash"))

"""
    WindowsTrash(user)

Windows' recycle bin, in the format of Windows 10 and later: in
`<drive>\\\$Recycle.Bin\\<user>`, the user by their security identifier, a deleted
item is `\$R` and six characters, and its `\$I` file says what it was.

It is written directly, not through the shell: the shell deletes what it finds
no room for in the bin for good, and does not say where it put the rest.
"""
struct WindowsTrash <: Trash
    user::String
end
# Windows' own whoami: with Git's tools in the PATH there is another one.
function WindowsTrash()
    whoami = joinpath(ENV["SystemRoot"], "System32", "whoami.exe")
    line = readchomp(`$whoami /user /fo csv /nh`)       # "machine\name","S-1-5-21-..."
    return WindowsTrash(strip(last(split(line, ',')), ['"', ' ']))
end

system_trash() = Sys.iswindows() ? WindowsTrash() : Sys.isapple() ? MacTrash() : Sys.islinux() ? FreedesktopTrash() :
    error("BonitoFiles has no trash for $(Sys.KERNEL) yet")

"Something in the trash: where it came from, where it is, and the file that says so (none on macOS)."
struct TrashedItem
    original::String
    location::String
    info::Union{Nothing,String}
end

# The top of the filesystem `path` is on: the last folder up from it on the
# same device.
function mount_top(path::String)
    dev = stat(path).device
    dir = path
    while !is_top(dir)
        up = dirname(dir)
        stat(up).device == dev || return dir
        dir = up
    end
    return dir
end

same_device(a::String, b::String) = stat(a).device == stat(b).device

# The trash folder for `path`: the home trash when on the same filesystem as
# home, else the filesystem's own (`$top/.Trash/$uid` when an admin made a
# sticky `.Trash`, else `$top/.Trash-$uid`, created as the spec says).
function trash_dir(t::FreedesktopTrash, path::String)
    mkpath(t.home)
    same_device(dirname(path), t.home) && return t.home
    top = mount_top(dirname(path))
    uid = string(Base.Libc.getuid())
    shared = joinpath(top, ".Trash")
    if isdir(shared) && !islink(shared) && (filemode(shared) & 0o1000) != 0
        dir = joinpath(shared, uid)
        mkpath(dir; mode = 0o700)
        return dir
    end
    dir = joinpath(top, ".Trash-" * uid)
    mkpath(dir; mode = 0o700)
    return dir
end

function trash_dir(t::MacTrash, path::String)
    mkpath(t.home)
    same_device(dirname(path), t.home) && return t.home
    dir = joinpath(mount_top(dirname(path)), ".Trashes", string(Base.Libc.getuid()))
    mkpath(dir; mode = 0o700)
    return dir
end

function trash_dir(t::WindowsTrash, path::String)
    top = mount_top(dirname(path))
    # As in Windows' own Explorer: no bin on a USB stick or a network drive.
    drive_type(top) === :fixed ||
        error("$(base_name(top)) has no recycle bin: Shift+Del deletes there, for good")
    bin = joinpath(top, "\$Recycle.Bin", t.user)
    isdir(bin) || make_recycle_bin(bin)
    return bin
end

# What makes Windows show the folder as the recycle bin.
function make_recycle_bin(bin::String)
    mkpath(bin)
    ini = joinpath(bin, "desktop.ini")
    write(ini, "[.ShellClassInfo]\r\nCLSID={645FF040-5081-101B-9F08-00AA002F954E}\r\n")
    hidden_system = 0x02 | 0x04
    for path in (dirname(bin), bin, ini)
        Base.windowserror(:SetFileAttributesW, 0 == @ccall "kernel32".SetFileAttributesW(path::Cwstring, hidden_system::UInt32)::Cint)
    end
end

# Percent-encoding for the info file's Path: everything but unreserved
# characters and '/'.
function trash_url(path::String)
    io = IOBuffer()
    for b in codeunits(path)
        c = Char(b)
        if isascii(c) && (isletter(c) || isdigit(c) || c in "-._~/")
            write(io, b)
        else
            print(io, '%', uppercase(string(b; base = 16, pad = 2)))
        end
    end
    return String(take!(io))
end

# A name free in the trash: the original, or "name.2.ext", "name.3.ext", ...
# The info file is created with O_EXCL, which is how the spec reserves a name
# against another program trashing at the same moment.
function reserve_info(info_dir::String, name::String)
    base, ext = splitext(name)
    for i in 1:100_000
        candidate = i == 1 ? name : string(base, '.', i, ext)
        info = joinpath(info_dir, candidate * ".trashinfo")
        io = try
            Base.Filesystem.open(info, Base.Filesystem.JL_O_WRONLY | Base.Filesystem.JL_O_CREAT |
                                       Base.Filesystem.JL_O_EXCL, 0o600)
        catch e
            e isa Base.IOError && e.code == Base.UV_EEXIST && continue
            rethrow()
        end
        return candidate, info, io
    end
    error("no free name for $name in $info_dir")
end

"""
    trash!(trash, path) -> TrashedItem

Move `path` (a file, a link, or a folder with everything in it) to the trash.
"""
function trash!(t::FreedesktopTrash, path::AbstractString)
    path = String(path)
    ispath(path) || islink(path) || throw(ArgumentError("$path does not exist"))
    dir = trash_dir(t, path)
    files, infos = joinpath(dir, "files"), joinpath(dir, "info")
    mkpath(files; mode = 0o700)
    mkpath(infos; mode = 0o700)
    name, info, io = reserve_info(infos, basename(path))
    try
        write(io, string("[Trash Info]\nPath=", trash_url(path), "\nDeletionDate=",
                         Dates.format(Dates.now(), Dates.dateformat"yyyy-mm-ddTHH:MM:SS"), "\n"))
    finally
        close(io)
    end
    location = joinpath(files, name)
    try
        Base.Filesystem.rename(path, location)
    catch
        rm(info)        # the reservation of a move that did not happen
        rethrow()
    end
    return TrashedItem(path, location, info)
end

function trash!(t::MacTrash, path::AbstractString)
    path = String(path)
    ispath(path) || islink(path) || throw(ArgumentError("$path does not exist"))
    dir = trash_dir(t, path)
    base, ext = splitext(basename(path))
    location = joinpath(dir, basename(path))
    i = 1
    while ispath(location) || islink(location)
        i += 1
        location = joinpath(dir, string(base, ' ', i, ext))
    end
    Base.Filesystem.rename(path, location)
    return TrashedItem(path, location, nothing)
end

# The `$I` file: a version, the size, when it was deleted (in 100 ns since 1601)
# and the path it had, in UTF-16 with its length in front.
function write_recycle_info(io::IO, path::String, size::Real; deleted::Real = time())
    name = transcode(UInt16, path * '\0')
    write(io, htol(Int64(2)), htol(round(Int64, size)), htol(round(Int64, (deleted + 11_644_473_600) * 1.0e7)),
          htol(Int32(length(name))), htol.(name))
end

function trash!(t::WindowsTrash, path::AbstractString)
    path = String(path)
    ispath(path) || islink(path) || throw(ArgumentError("$path does not exist"))
    dir = trash_dir(t, path)
    ext = splitext(basename(path))[2]
    size = tree_size(path)
    random_id() = String(rand(['A':'Z'; '0':'9'], 6))
    id = random_id()
    while ispath(joinpath(dir, "\$I" * id * ext))
        id = random_id()
    end
    info, location = joinpath(dir, "\$I" * id * ext), joinpath(dir, "\$R" * id * ext)
    open(io -> write_recycle_info(io, path, size), info, "w")
    try
        Base.Filesystem.rename(path, location)
    catch
        rm(info)        # of a move that did not happen
        rethrow()
    end
    return TrashedItem(path, location, info)
end

"""
    restore!(item::TrashedItem) -> String

Put a trashed item back where it was, and return that path. Fails, leaving it
in the trash, when something new took its place.
"""
function restore!(item::TrashedItem)
    (ispath(item.original) || islink(item.original)) &&
        error("can't restore $(item.original): something else is there now")
    ispath(item.location) || islink(item.location) ||
        error("can't restore $(item.original): it is no longer in the trash")
    mkpath(dirname(item.original))
    Base.Filesystem.rename(item.location, item.original)
    item.info === nothing || rm(item.info; force = true)
    return item.original
end
