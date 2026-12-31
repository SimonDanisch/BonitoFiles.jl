# BonitoFiles.jl

A file explorer for the browser, written in Julia with
[Bonito](https://github.com/SimonDanisch/Bonito.jl). It shows the files of the
machine Julia runs on, in a list or a mosaic of thumbnails, with previews of
pictures, videos, PDFs, 3D models, code and tables. It has the selection,
shortcuts and undoable deletes of Windows Explorer, and a path bar you can
type in.

![The mosaic of a folder of pictures, with the preview pane](assets/screenshots/mosaic.png)

## Quick start

```julia
using BonitoFiles, Bonito
server = Bonito.Server(explorer(homedir()), "127.0.0.1", 8080)
```

Then open `http://127.0.0.1:8080`. [`explorer`](@ref) returns a Bonito `App`, so
it also works anywhere else an app does: displayed in VS Code or a notebook,
put into another app's page, or returned from `bt_julia_eval` in BonitoAgents
(⤢ opens it in a tab of its own). `explorer("/")` shows the whole disk, on Windows
all drives.

The explorer can do anything to the files that the Julia process can. It has
no users or permissions of its own: only serve it where the people who can
open the page may do that, behind a login when it is on a network.

## What it does

- **Two views**, a list and a mosaic, each with its own icon size (the slider,
  or Ctrl + mouse wheel).
- **Thumbnails** of pictures, videos, PDFs and 3D models, made once per file
  version and kept on disk, so a folder seen once shows them at once. Those of
  videos and PDFs need `ffmpeg` and `pdftoppm`: the installed ones are used, else
  they are fetched when the first such file is shown (235 MB, once).
- **Previews** of pictures, videos, sound, PDFs, web pages, 3D models (turn,
  zoom, wireframe), code with syntax colors, Markdown, CSV tables and Jupyter
  notebooks. Enter or a double click shows a file over the whole explorer.
- **A path bar you can type in**: paste a path, edit it, Tab completes a name.
- **Search by regex** over an index of every name below the explorer's
  folder; a `/` in the pattern searches whole paths.
- **Windows Explorer's keys and mouse**: Shift and Ctrl clicks, a rubber
  band, type-ahead, F2, Ctrl+C/X/V, drag to move and Ctrl+drag to copy.
- **Safe deletes**: Delete moves to the trash and Ctrl+Z brings it back;
  Shift+Delete asks first. Every change can be undone.
- **Favorites and most used folders** in the sidebar, nothing else.
- **Files in and out**: drop files from your computer onto a folder to upload
  them, download from the context menu.

The 3D models' thumbnails are rendered by the browser on its GPU with the same
viewer as the preview, and sent back to be kept with the others:

![3D models: thumbnails and the preview](assets/screenshots/models.png)

Searching by regex, with the folder each match is in:

![Search results for a regex](assets/screenshots/search.png)

The path bar completes names as you type:

![The path bar's completion](assets/screenshots/pathbar.png)

Code is shown with syntax colors:

![A Julia file in the preview](assets/screenshots/code.png)

It follows the browser's light or dark mode:

![The light theme](assets/screenshots/light.png)

These screenshots are taken while the documentation builds, with
[Kuroko](https://github.com/SimonDanisch/Kuroko.jl) driving a headless browser,
the same way the tests use the explorer.
