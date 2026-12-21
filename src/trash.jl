# Deleting is moving to the trash, where the desktop's own trash can shows it
# and an undo puts it back. Linux follows the freedesktop.org trash spec (the
# one KDE, GNOME and every file manager there share); macOS uses ~/.Trash.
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

system_trash() = Sys.isapple() ? MacTrash() : Sys.islinux() ? FreedesktopTrash() :
    error("BonitoFiles has no trash for $(Sys.KERNEL) yet")

"Something in the trash: where it came from, where it is, and its freedesktop info file."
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
    while dir != "/"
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
