"""
    BonitoFiles

A file explorer for the browser, written with Bonito: `explorer("/")` is an
app showing the whole disk of the machine Julia runs on. Lists and mosaics
with thumbnails, previews of images, video, PDFs, 3D models, code and tables,
an editable path bar with completion, regex search over a name index, and
Windows Explorer's selection, shortcuts and undoable deletes.
"""
module BonitoFiles

using Bonito: Bonito, App, CSS, DOM, Session, Styles, @js_str
using Observables: Observable, on
import BonitoWidgets
import ColorTypes
import Dates
import FileWatching
import FixedPointNumbers
import JSON
import JpegTurbo
import Markdown
import PNGFiles
import SHA
import TOML

export explorer, FilesContext, files_context

include("kinds.jl")
include("paths.jl")
include("listing.jl")
include("userstate.jl")
include("trash.jl")
include("operations.jl")
include("index.jl")
include("media_tools.jl")
include("thumbnails.jl")
include("context.jl")
include("icons.jl")
include("preview.jl")
include("styles.jl")
include("explorer.jl")

# Opens the JPEG library while there is one thread using it. On Julia 1.12 the
# first calls into it fail when several threads make them at once ("could not
# load symbol"), and thumbnails are made on several.
__init__() = (JpegTurbo.jpeg_encode(zeros(ColorTypes.RGB{FixedPointNumbers.N0f8}, 1, 1)); nothing)

end
