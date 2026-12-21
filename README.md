# BonitoFiles.jl

[![CI](https://github.com/SimonDanisch/BonitoFiles.jl/actions/workflows/CI.yml/badge.svg)](https://github.com/SimonDanisch/BonitoFiles.jl/actions/workflows/CI.yml)
[![Docs](https://img.shields.io/badge/docs-dev-blue.svg)](https://SimonDanisch.github.io/BonitoFiles.jl/dev/)

A file explorer for the browser, written in Julia with
[Bonito](https://github.com/SimonDanisch/Bonito.jl): the files of the machine
Julia runs on, in a list or a mosaic of thumbnails, with previews of pictures,
videos, PDFs, 3D models, code and tables. Windows Explorer's selection,
shortcuts and undoable deletes, and a path bar you can type in.

![The mosaic of a folder of pictures](https://SimonDanisch.github.io/BonitoFiles.jl/dev/assets/screenshots/mosaic.png)

```julia
using BonitoFiles, Bonito
server = Bonito.Server(explorer(homedir()), "127.0.0.1", 8080)
```

Then open `http://127.0.0.1:8080`. `explorer` returns a Bonito `App`: display
it in VS Code or a notebook, put it into a page of your own, or return it from
`bt_julia_eval` in BonitoAgents to look at a worker's disk.

- **A list and a mosaic**, each with its own icon size
- **Thumbnails** of pictures, videos, PDFs and 3D models (rendered on the
  browser's GPU), kept on disk per file version
- **Previews**: pictures, video, sound, PDF, 3D models, code with syntax
  colors, Markdown, CSV tables, Jupyter notebooks
- **An editable path bar** with completion: paste a path, edit it, Tab
- **Regex search** over an index of every name below the folder; `/`
  searches whole paths
- **Windows Explorer's keys and mouse**, drag and drop, uploads by dropping
  files from your computer
- **Safe deletes**: to the trash, Ctrl+Z brings it back; everything can be
  undone
- **Favorites and most used folders** in the sidebar

![3D models](https://SimonDanisch.github.io/BonitoFiles.jl/dev/assets/screenshots/models.png)

![Search results](https://SimonDanisch.github.io/BonitoFiles.jl/dev/assets/screenshots/search.png)

The explorer can do anything to the files the Julia process can; it has no
users or permissions of its own. See the
[documentation](https://SimonDanisch.github.io/BonitoFiles.jl/dev/) for
serving it, the shortcuts, and how search and thumbnails work.

BonitoFiles runs on Linux and macOS (Windows has no trash support yet).
