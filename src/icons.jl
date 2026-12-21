# Icons, drawn with `currentColor` in BonitoWidgets' 16×16 stroke style: one
# per file kind (the browser clones them into list and mosaic cells), and the
# toolbar's.

using BonitoWidgets: icon_svg
using Bonito: SVG

# A sheet of paper with a folded corner, and something on it.
paper(marks...) = icon_svg(SVG.path(d = "M3.5 1.5h6l3 3v10h-9z"), SVG.path(d = "M9.5 1.5v3h3"), marks...)

kind_icon(::FolderKind) = icon_svg(SVG.path(d = "M1.5 3.5h4.5l1.5 1.5h7v8.5h-13z"))
kind_icon(::OtherKind) = paper()
kind_icon(::Union{ImageKind,ConvertedImageKind}) =
    icon_svg(SVG.rect(x = "1.5", y = "2.5", width = "13", height = "11", rx = "1.5"),
             SVG.circle(cx = "5.5", cy = "6", r = "1.2"), SVG.path(d = "M1.5 12l4-4 3 3 2-2 4 4"))
kind_icon(::VideoKind) =
    icon_svg(SVG.rect(x = "1.5", y = "3.5", width = "13", height = "9", rx = "1.5"), SVG.path(d = "M6.5 6v4l3.5-2z"))
kind_icon(::AudioKind) = icon_svg(SVG.path(d = "M6 12.5V3.5l7-1.5v9"), SVG.circle(cx = "4.5", cy = "12.5", r = "1.5"),
                                  SVG.circle(cx = "11.5", cy = "11", r = "1.5"))
kind_icon(::PDFKind) = paper(SVG.path(d = "M5.5 8.5h5M5.5 10.5h5M5.5 12.5h3"))
kind_icon(::MeshKind) = icon_svg(SVG.path(d = "M8 1.5l6 3.5v6l-6 3.5-6-3.5V5z"), SVG.path(d = "M2 5l6 3.5L14 5M8 8.5v6"))
kind_icon(::TextKind) = paper(SVG.path(d = "M6 8l-1.5 1.5L6 11M10 8l1.5 1.5L10 11"))
kind_icon(::MarkdownKind) = paper(SVG.path(d = "M5 12V8l1.5 2L8 8v4M10.5 8v4M9.5 11l1 1 1-1"))
kind_icon(::TableKind) = icon_svg(SVG.rect(x = "1.5", y = "2.5", width = "13", height = "11", rx = "1"),
                                  SVG.path(d = "M1.5 6h13M1.5 9.5h13M6 2.5v11"))
kind_icon(::NotebookKind) = icon_svg(SVG.rect(x = "2.5", y = "1.5", width = "11", height = "13", rx = "1"),
                                     SVG.path(d = "M5 4.5h6M5 7h6M5 9.5h3"), SVG.circle(cx = "11", cy = "11.5", r = "1"))
kind_icon(::HTMLKind) = icon_svg(SVG.circle(cx = "8", cy = "8", r = "6.5"),
                                 SVG.path(d = "M1.5 8h13M8 1.5c-2.5 3-2.5 10 0 13M8 1.5c2.5 3 2.5 10 0 13"))
kind_icon(::ArchiveKind) = icon_svg(SVG.rect(x = "2.5", y = "1.5", width = "11", height = "13", rx = "1"),
                                    SVG.path(d = "M8 1.5v2M8 4.5v1M8 6.5v1"), SVG.rect(x = "6.8", y = "8.5", width = "2.4", height = "2.5"))

# Every kind's icon, for the browser to clone from; `data-kind` is its code.
kind_icons() = DOM.div([DOM.span(kind_icon(kind); dataKind = code, class = "bf-kind-icon bf-kind-$code")
                        for (kind, code) in sort!([k() => c for (k, c) in KIND_CODES]; by = last)];
                       class = "bf-icon-sheet")

icon_back() = icon_svg(SVG.path(d = "M13 8H3M7 4L3 8l4 4"))
icon_forward() = icon_svg(SVG.path(d = "M3 8h10M9 4l4 4-4 4"))
icon_up() = icon_svg(SVG.path(d = "M8 13V3M4 7l4-4 4 4"))
icon_refresh() = icon_svg(SVG.path(d = "M13 8a5 5 0 1 1-1.5-3.5M13 2.5v3h-3"))
icon_new_folder() = icon_svg(SVG.path(d = "M1.5 3.5h4.5l1.5 1.5h7v8.5h-13z"), SVG.path(d = "M8 7.5v4M6 9.5h4"))
icon_cut() = icon_svg(SVG.circle(cx = "4.5", cy = "12", r = "2"), SVG.circle(cx = "11.5", cy = "12", r = "2"),
                      SVG.path(d = "M5.8 10.5L11 2M10.2 10.5L5 2"))
icon_copy() = icon_svg(SVG.rect(x = "5.5", y = "5.5", width = "8", height = "9", rx = "1"),
                       SVG.path(d = "M10.5 5.5v-3a1 1 0 0 0-1-1h-6a1 1 0 0 0-1 1v8a1 1 0 0 0 1 1h2"))
icon_paste() = icon_svg(SVG.rect(x = "3", y = "2.5", width = "10", height = "12", rx = "1"),
                        SVG.path(d = "M6 2.5V1.5h4v1M5.5 7h5M5.5 9.5h5M5.5 12h3"))
icon_rename() = icon_svg(SVG.path(d = "M2 13.5h3l8-8-3-3-8 8z"), SVG.path(d = "M9 4l3 3"))
icon_delete() = icon_svg(SVG.path(d = "M2.5 4h11M6 4V2.5h4V4M4 4l.7 10h6.6L12 4M6.5 6.5v5M9.5 6.5v5"))
icon_undo() = icon_svg(SVG.path(d = "M5 3L2 6l3 3M2 6h7.5a4 4 0 0 1 0 8H6"))
icon_redo() = icon_svg(SVG.path(d = "M11 3l3 3-3 3M14 6H6.5a4 4 0 0 0 0 8H10"))
icon_list() = icon_svg(SVG.path(d = "M5.5 4h8M5.5 8h8M5.5 12h8M2.5 4h.5M2.5 8h.5M2.5 12h.5"))
icon_grid() = icon_svg(SVG.rect(x = "2", y = "2", width = "5", height = "5", rx = "0.5"),
                       SVG.rect(x = "9", y = "2", width = "5", height = "5", rx = "0.5"),
                       SVG.rect(x = "2", y = "9", width = "5", height = "5", rx = "0.5"),
                       SVG.rect(x = "9", y = "9", width = "5", height = "5", rx = "0.5"))
icon_preview() = icon_svg(SVG.rect(x = "1.5", y = "2.5", width = "13", height = "11", rx = "1.5"), SVG.path(d = "M9.5 2.5v11"))
icon_hidden() = icon_svg(SVG.path(d = "M1.5 8s2.5-4.5 6.5-4.5S14.5 8 14.5 8 12 12.5 8 12.5 1.5 8 1.5 8z"),
                         SVG.circle(cx = "8", cy = "8", r = "2"))
icon_search() = icon_svg(SVG.circle(cx = "7", cy = "7", r = "4.5"), SVG.path(d = "M10.5 10.5l3.5 3.5"))
icon_star() = icon_svg(SVG.path(d = "M8 1.8l1.9 3.9 4.3.6-3.1 3 .7 4.3L8 11.6l-3.8 2 .7-4.3-3.1-3 4.3-.6z"))
icon_clock() = icon_svg(SVG.circle(cx = "8", cy = "8", r = "6.5"), SVG.path(d = "M8 4.5V8l2.5 1.5"))
icon_sort() = icon_svg(SVG.path(d = "M4.5 2.5v11M2 11l2.5 2.5L7 11M11.5 13.5v-11M9 5l2.5-2.5L14 5"))
