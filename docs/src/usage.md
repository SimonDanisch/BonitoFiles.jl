# Using it

## Opening an explorer

```julia
explorer(root; start = root, layout = :last, context = files_context())
```

shows the folder `root` and everything below it, opened at `start`. The page
can only ask for paths below `root` (a symbolic link below it is followed
wherever it points). Each browser tab that opens the app has its own folder,
selection and back/forward history; a new one (a reload, the app opened in
another tab) starts where the last one was. They share one
[`FilesContext`](@ref). `layout` is `:list`, `:mosaic`, `:last` (the one used
last), or `:contents`: a mosaic for a folder of pictures, videos or 3D models,
else a list.

In a small place, a card in a page or a phone, the preview pane, the favorites
and some columns make room for the files.

### In BonitoAgents

Return it from `bt_julia_eval` and it shows in the chat:

```julia
using BonitoFiles
explorer("/")
```

⤢ on the result opens it in a browser tab of its own. The worker runs it, so
it shows that worker's disk.

### In a Bonito app

`explorer` returns an `App`; to put the explorer into a page of your own,
render it like any other app, inside an element that gives it a height:

```julia
using Bonito, BonitoFiles
files = explorer(homedir())
app = App() do
    DOM.div(DOM.h1("My files"), DOM.div(files; style = Styles("height" => "80vh")))
end
```

It is at least 420 pixels high, unless a CSS variable around it says otherwise
(`--bf-min-height`).

Enter or a double click shows a file over the whole explorer. A page that wants
to open some files itself cancels the `bonitofiles:open` event, which bubbles up
from the explorer. Its `detail` has the file's `path` and `kind` (`text`,
`markdown`, `table`, `image`, `video`, `pdf`, `mesh`, `other`, ...):

```js
element.addEventListener("bonitofiles:open", event => {
    if (event.detail.kind !== "text") return;
    event.preventDefault();
    edit(event.detail.path);
});
```

## What explorers share

A [`FilesContext`](@ref) holds what all explorers in a Julia process share:

| | |
|:--|:--|
| `cache` | thumbnails and search indexes (`~/.cache/BonitoFiles` on Linux, `%LOCALAPPDATA%\BonitoFiles` on Windows) |
| `state` | favorites, most used folders and view settings (`~/.local/share/BonitoFiles/state.json` on Linux, `%APPDATA%\BonitoFiles\state.json` on Windows) |
| `trash` | where Delete moves things (the system's trash) |
| the undo history | so Ctrl+Z works across explorers |
| the clipboard | copy in one explorer, paste in another |

`explorer` uses [`files_context`](@ref)`()` unless given another. Give each
user their own context when several people use one server:

```julia
alice = FilesContext(; cache = "/srv/alice/cache", state = "/srv/alice/state.json")
explorer("/home/alice"; context = alice)
```

## Search

The search box takes a regular expression (PCRE). It matches names, case
insensitive unless the pattern has a capital letter. A `/` in the pattern
matches against whole paths, so `src/.*\.jl$` finds Julia files in any `src`
folder. Search looks below the folder shown.

The first search builds an index of every name below the explorer's folder,
in the background, and keeps it in the cache.
An index older than `index_max_age` seconds (10 minutes by default) is used
while a new one is built, and the results update when it is in. A folder
below the root is walked directly while there is no index yet. Kernel and
network filesystems (`/proc`, `/sys`, NFS, ...) are not indexed.

## Thumbnails and previews

Pictures are scaled with JpegTurbo and PNGFiles; other picture formats
(`webp`, `heic`, `tiff`, `hdr`, ...) and videos with ffmpeg, PDFs with
pdftoppm. The ones installed on the machine are used. Without them, the first
such file fetches both once (235 MB, into the cache folder) and shows its icon
until they are there. 3D models (`stl`,
`obj` with its `.mtl` and textures, `ply`, `off`, `glb`, `gltf`) are rendered
by the browser and sent back. A thumbnail is kept per file version and size,
on disk and the most recent in memory; a file that can't have one (a broken
picture) is remembered too, so it isn't tried again.

Previews of pictures, videos, sound, PDFs and web pages are the browser's
own, read from the file with range requests: a video seeks without being sent
whole. Text, code, Markdown, CSV and notebooks are read on the Julia side
(the first 256 KB, the first 300 rows of a table).

## Deleting and undoing

Delete moves the selection to the trash: the freedesktop trash on Linux (the
one desktop file managers use), `~/.Trash` on macOS, the recycle bin on Windows.
Ctrl+Z restores it. Shift+Delete deletes for good, after asking. Renames, new
folders, moves, copies and uploads can be undone and redone too (Ctrl+Z, Ctrl+Y).

As in Windows' own Explorer, USB sticks and network drives there have no recycle
bin: Delete says so, and Shift+Delete deletes. A drive itself can't be moved,
renamed or deleted.

A paste where names are taken asks whether to replace, skip or keep both
(`name (2).ext`); a copy into the same folder is named `name - Copy.ext`.
