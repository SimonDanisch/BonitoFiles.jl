# Paths as the explorer uses them: absolute, spelled as on the disk, with the
# system's separator and none at the end. "/" holds everything. On Linux and
# macOS that is the top folder; on Windows it stands for the computer, whose
# entries are the drives (Explorer's "This PC", which has no path of its own).

const TOP = "/"

# What may separate the names in a path somebody types.
const SEPARATORS = Sys.iswindows() ? ('\\', '/') : ('/',)

"Whether `path` is the top of a filesystem: `/`, a drive, or a network share."
is_top(path::AbstractString) = dirname(path) == path

# A path made absolute and plain: `~` expanded, `.`/`..` and doubled or
# trailing separators gone.
function clean_path(path::AbstractString)
    p = String(strip(path))
    if Sys.iswindows()
        p in ("/", "\\") && return TOP
        # "C:" alone would be the folder this process has open on that drive.
        occursin(r"^[A-Za-z]:$", p) && (p *= '\\')
        # Julia leaves `~` alone here.
        startswith(p, r"~($|[/\\])") && (p = homedir() * p[2:end])
    end
    p = rstrip(normpath(abspath(expanduser(p))), SEPARATORS)
    isempty(p) && return TOP
    Sys.iswindows() || return String(p)
    drive_first = uppercasefirst(String(p))
    return endswith(drive_first, ':') ? drive_first * '\\' : drive_first
end

"""
    spelled_on_disk(path) -> String

`path` with its letters' case as it is on the disk. Windows and macOS find
`C:\\users` as well, but everything here compares paths as text.
"""
function spelled_on_disk(path::String)
    (Sys.islinux() || is_top(path)) && return path
    dir, name = spelled_on_disk(dirname(path)), basename(path)
    names = try
        readdir(dir; sort = false)
    catch e
        # A folder one may go through, but not list.
        e isa Base.IOError || rethrow()
        String[]
    end
    name in names && return joinpath(dir, name)
    found = findfirst(n -> lowercase(n) == lowercase(name), names)
    return joinpath(dir, found === nothing ? name : names[found])
end

parent_dir(path::String) = Sys.iswindows() && is_top(path) ? TOP : dirname(path)

"What a folder is called: its name, `C:`, `/` or `This PC`."
function base_name(path::String)
    path == TOP && return Sys.iswindows() ? "This PC" : TOP
    return is_top(path) ? String(rstrip(path, SEPARATORS)) : basename(path)
end

join_path(dir::String, name::AbstractString) =
    Sys.iswindows() && dir == TOP ? name * "\\" : joinpath(dir, name)

same_text(a::AbstractString, b::AbstractString) = Sys.iswindows() ? lowercase(a) == lowercase(b) : a == b

"Whether `path` is `root` or inside it."
function within(root::AbstractString, path::AbstractString)
    root == TOP && return true
    inside = joinpath(root, "")         # with the separator at the end
    return same_text(path, root) || same_text(first(path, length(inside)), inside)
end

"The names of the folders from `root` down to `path`, which is in it."
function names_below(root::String, path::String)
    below = Sys.iswindows() && root == TOP ? path : chop(path; head = length(root), tail = 0)
    return split(below, SEPARATORS; keepempty = false)
end

# As a search for whole paths sees it: a `\` in a regex means something else.
slashed(path::String) = Sys.iswindows() ? replace(path, '\\' => '/') : path

# ── Folders ─────────────────────────────────────────────────────────────────

"A drive of a Windows computer, an entry of `/`: what a folder's directory entry is in it."
struct Drive
    name::String        # "C:"
end
Base.isdir(::Drive) = true
Base.islink(::Drive) = false

# The drives that have something in them (a card reader is a drive without a card too).
function drives()
    there = @ccall "kernel32".GetLogicalDrives()::UInt32
    all = [Drive(letter * ":") for (i, letter) in enumerate('A':'Z') if there >> (i - 1) & 1 == 1]
    return filter(d -> (st = readable_stat(join_path(TOP, d.name)); st !== nothing && isdir(st)), all)
end

# The entries of a folder with the type of each, known from the folder itself,
# so a link is told without a `stat`.
read_folder(dir::String) = Sys.iswindows() && dir == TOP ? drives() : Base.Filesystem._readdirx(dir)

# `stat`, or `nothing` where it fails: a link that loops, or an entry we may
# list but not look at. A missing file is no failure (`ispath` is false).
function readable_stat(path::String)
    return try
        stat(path)
    catch e
        e isa Base.IOError || rethrow()
        nothing
    end
end

# A dot file, or one with Windows' hidden attribute, which every drive has too.
function is_hidden(path::String, name::String)
    startswith(name, '.') && return true
    (Sys.iswindows() && !is_top(path)) || return false
    attributes = @ccall "kernel32".GetFileAttributesW(path::Cwstring)::UInt32
    return attributes != typemax(UInt32) && attributes & 0x02 != 0
end

# What kind of drive the one with the top folder `top` is.
drive_type(top::String) =
    (:unknown, :none, :removable, :fixed, :network, :cd, :memory)[1 + @ccall "kernel32".GetDriveTypeW(joinpath(top, "")::Cwstring)::UInt32]
