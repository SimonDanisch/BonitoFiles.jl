# What a file is, for its icon, its thumbnail and its preview. Chosen once by
# extension; every per-kind behaviour (thumbnail, preview) is a method on these
# types. The browser gets the kind as a small code (`kind_code`) per entry.

abstract type FileKind end
struct FolderKind <: FileKind end
struct OtherKind <: FileKind end
# Images the browser draws itself.
struct ImageKind <: FileKind end
# Images the browser can't draw (tiff, heic, psd): ffmpeg turns them into JPEGs.
struct ConvertedImageKind <: FileKind end
struct VideoKind <: FileKind end
struct AudioKind <: FileKind end
struct PDFKind <: FileKind end
struct MeshKind <: FileKind end
struct TextKind <: FileKind end
struct MarkdownKind <: FileKind end
struct TableKind <: FileKind end
struct NotebookKind <: FileKind end
struct HTMLKind <: FileKind end
struct ArchiveKind <: FileKind end

const KIND_CODES = Dict{DataType,UInt8}(
    FolderKind => 0, OtherKind => 1, ImageKind => 2, ConvertedImageKind => 3, VideoKind => 4,
    AudioKind => 5, PDFKind => 6, MeshKind => 7, TextKind => 8, MarkdownKind => 9,
    TableKind => 10, NotebookKind => 11, HTMLKind => 12, ArchiveKind => 13)

kind_code(k::FileKind) = KIND_CODES[typeof(k)]

const EXTENSION_KINDS = let kinds = Dict{String,FileKind}()
    add(kind, exts...) = foreach(e -> kinds[e] = kind, exts)
    add(ImageKind(), "png", "jpg", "jpeg", "jfif", "gif", "webp", "svg", "avif", "bmp", "ico", "apng")
    add(ConvertedImageKind(), "tif", "tiff", "heic", "heif", "psd", "tga", "exr", "hdr", "jxl")
    add(VideoKind(), "mp4", "m4v", "mov", "mkv", "webm", "avi", "wmv", "flv", "mpg", "mpeg", "m2ts", "3gp", "ogv")
    add(AudioKind(), "mp3", "wav", "ogg", "oga", "flac", "m4a", "aac", "opus", "wma")
    add(PDFKind(), "pdf")
    add(MeshKind(), "obj", "stl", "ply", "off", "glb", "gltf")
    add(MarkdownKind(), "md", "markdown")
    add(TableKind(), "csv", "tsv")
    add(NotebookKind(), "ipynb")
    add(HTMLKind(), "html", "htm")
    add(ArchiveKind(), "zip", "tar", "gz", "tgz", "bz2", "xz", "zst", "7z", "rar", "jar", "deb", "rpm", "dmg", "iso")
    add(TextKind(), "txt", "log", "jl", "py", "js", "mjs", "ts", "tsx", "jsx", "json", "toml", "yaml", "yml",
        "xml", "c", "h", "cpp", "hpp", "cc", "cu", "rs", "go", "java", "kt", "swift", "rb", "lua", "r", "m",
        "sh", "bash", "zsh", "fish", "ps1", "bat", "css", "scss", "sql", "ini", "cfg", "conf", "env", "tex",
        "bib", "rst", "org", "diff", "patch", "glsl", "wgsl", "frag", "vert", "comp", "cmake", "mk",
        "gitignore", "dockerfile", "makefile", "lock", "svelte", "vue", "zig", "nim", "jsonl", "ndjson")
    kinds
end

# Files known by their whole name rather than an extension.
const NAME_KINDS = Dict{String,FileKind}("Makefile" => TextKind(), "Dockerfile" => TextKind(),
    "LICENSE" => TextKind(), "README" => TextKind(), "Project.toml" => TextKind(), "Manifest.toml" => TextKind())

extension(name::AbstractString) = (i = findlast('.', name); i === nothing || i == 1 ? "" : lowercase(name[nextind(name, i):end]))

file_kind(name::AbstractString) =
    get(NAME_KINDS, name) do
        get(EXTENSION_KINDS, extension(name), OtherKind())
    end
