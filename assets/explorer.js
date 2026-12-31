// The explorer's browser side (explorer.jl renders the DOM it drives).
//
// Julia sends folders and search results as columns (names, kinds, flags,
// sizes, times); this module sorts them, draws the visible part of the list or
// mosaic from a pool of cells, and turns mouse and keyboard into requests:
// navigate, rename, trash, paste, thumbnails for what is on screen, a preview
// of the selection. One message channel each way, `to_julia` and `to_js`,
// both carrying {type, ...} objects.
//
// Shortcuts follow Windows Explorer: arrows, Home/End, PageUp/PageDown with
// Shift and Ctrl, Enter, Backspace / Alt+Left back, Alt+Right forward, Alt+Up
// up, F2 rename, Del to the trash, Shift+Del delete, Ctrl+A/C/X/V/Z/Y,
// Ctrl+Shift+N new folder, Ctrl+L / Alt+D / F4 path bar, Ctrl+F / Ctrl+E / F3
// search, F5 refresh, Alt+Enter properties, Alt+P preview pane,
// Ctrl+Shift+1..6 views, Ctrl+wheel icon size, Shift+F10 menu, type-ahead.

const KIND = { FOLDER: 0, OTHER: 1, IMAGE: 2, CONVERTED: 3, VIDEO: 4, AUDIO: 5, PDF: 6, MESH: 7,
               TEXT: 8, MARKDOWN: 9, TABLE: 10, NOTEBOOK: 11, HTML: 12, ARCHIVE: 13 };
const KIND_NAMES = ["Folder", "File", "Image", "Image", "Video", "Audio", "PDF document", "3D model",
                    "Text", "Markdown", "Table", "Notebook", "Web page", "Archive"];
// The kinds as the "bonitofiles:open" event names them.
const KIND_IDS = Object.keys(KIND).map(k => k.toLowerCase());
const THUMBNAILED = new Set([KIND.IMAGE, KIND.CONVERTED, KIND.VIDEO, KIND.PDF, KIND.MESH]);
const FLAG_LINK = 1, FLAG_BROKEN = 2, FLAG_HIDDEN = 4;
// thumbnails.jl :: THUMBNAIL_STEPS
const THUMBNAIL_STEPS = [64, 128, 256, 512, 1024, 2048];
// Models bigger than this keep their icon: rendering one means downloading it.
const MESH_THUMBNAIL_BYTES = 64 * 1024 * 1024;
const SCALES = { list: [16, 64], grid: [48, 512] };
// Ctrl+Shift+1..6, Windows' extra large, large, medium, small icons, list, details.
const VIEW_PRESETS = [["grid", 256], ["grid", 160], ["grid", 96], ["grid", 64], ["list", 32], ["list", 20]];
const UPLOAD_CHUNK = 1024 * 1024;

const collator = new Intl.Collator(undefined, { numeric: true, sensitivity: "base" });

// The parts of a path, as the machine the files are on writes it (src/paths.jl):
// with "/" or "\". "/" is what holds everything; on Windows those are the drives,
// whose own paths end in the separator ("C:\"). One per explorer, since a page can
// show folders of several machines.
export class Paths {
    constructor(separator) {
        this.separator = separator;
        this.drives = separator === "\\";
    }
    isDrive(path) { return this.drives && /^[A-Za-z]:\\$/.test(path); }
    join(dir, name) {
        if (this.drives && dir === "/") return name + this.separator;
        return dir.endsWith(this.separator) ? dir + name : dir + this.separator + name;
    }
    dir(path) {
        if (this.isDrive(path)) return "/";
        const dir = path.slice(0, path.lastIndexOf(this.separator) + 1);
        return dir === "/" || this.isDrive(dir) ? dir : dir.slice(0, -1);
    }
    base(path) {
        if (path === "/") return this.drives ? "This PC" : "/";
        return this.isDrive(path) ? path.slice(0, -1) : path.slice(path.lastIndexOf(this.separator) + 1);
    }
    // `path` as seen from the folder `from`: "src/utils", or "." for the folder itself.
    relative(path, from) {
        if (path === from) return ".";
        const top = this.drives && from === "/" ? "" : this.join(from, "");
        return path.startsWith(top) ? path.slice(top.length) : path;
    }
}
function extension(name) { const i = name.lastIndexOf("."); return i <= 0 ? "" : name.slice(i + 1).toLowerCase(); }
function thumbnailStep(px) { return THUMBNAIL_STEPS.find(s => s >= px) ?? THUMBNAIL_STEPS[THUMBNAIL_STEPS.length - 1]; }

function formatSize(bytes) {
    if (bytes < 1024) return `${bytes} bytes`;
    const units = ["KB", "MB", "GB", "TB"];
    let v = bytes / 1024, u = 0;
    while (v >= 1024 && u < units.length - 1) { v /= 1024; u++; }
    return `${v < 10 ? v.toFixed(1) : Math.round(v).toLocaleString()} ${units[u]}`;
}
const dateFormat = new Intl.DateTimeFormat(undefined, { year: "numeric", month: "2-digit", day: "2-digit",
                                                        hour: "2-digit", minute: "2-digit" });
function formatTime(seconds) { return seconds > 0 ? dateFormat.format(new Date(seconds * 1000)) : ""; }
function countLabel(n) { return n === 1 ? "1 item" : `${n.toLocaleString()} items`; }

// A folder listing or search results: columns, one row per entry.
class Entries {
    constructor(msg, search, paths) {
        this.search = search;
        this.names = msg.names;
        this.kinds = msg.kinds;
        this.flags = msg.flags;
        this.sizes = msg.sizes;
        this.mtimes = msg.mtimes;
        this.dir = msg.dir ?? null;
        this.dirs = msg.dirs ?? null;
        this.dirIds = msg.dir_ids ?? null;
        const n = this.names.length;
        this.paths = new Array(n);
        for (let i = 0; i < n; i++) this.paths[i] = paths.join(this.dirOf(i), this.names[i]);
        this.index = new Map();
        for (let i = 0; i < n; i++) this.index.set(this.paths[i], i);
    }
    get length() { return this.names.length; }
    dirOf(i) { return this.search ? this.dirs[this.dirIds[i]] : this.dir; }
    isFolder(i) { return this.kinds[i] === KIND.FOLDER; }
    typeName(i) {
        if (this.kinds[i] === KIND.FOLDER) return "Folder";
        const ext = extension(this.names[i]);
        return ext ? `${ext.toUpperCase()} file` : KIND_NAMES[this.kinds[i]];
    }
}

// Thumbnails as blob URLs, the most recent few thousand. `latest` holds the
// newest picture of each file version, shown while a bigger one is coming.
class Thumbnails {
    constructor(limit = 4000) {
        this.limit = limit;
        this.urls = new Map();        // key -> blob URL
        this.latest = new Map();      // path|mtime -> blob URL
        this.none = new Set();        // keys without a thumbnail
        this.waiting = new Set();     // keys whose tool Julia is fetching
    }
    get(key) { return this.urls.get(key); }
    put(key, version, blob) {
        const url = URL.createObjectURL(blob);
        this.urls.set(key, url);
        this.latest.set(version, url);
        while (this.urls.size > this.limit) {
            const [old, oldUrl] = this.urls.entries().next().value;
            this.urls.delete(old);
            for (const [v, u] of this.latest) if (u === oldUrl) { this.latest.delete(v); break; }
            URL.revokeObjectURL(oldUrl);
        }
        return url;
    }
}

export class Explorer {
    constructor(root, toJulia, toJs, dialogOpen, meshUrl) {
        this.root = root;
        this.toJulia = toJulia;
        this.meshUrl = meshUrl;
        const q = s => root.querySelector(s);
        this.el = {
            pathInput: q(".bf-path-input"), complete: q(".bf-complete"), searchInput: q(".bf-search-input"),
            commands: q(".bf-commands"), nav: q(".bf-nav"), scale: q(".bf-scale"),
            content: q(".bf-content"), header: q(".bf-header"), scroller: q(".bf-scroller"), sizer: q(".bf-sizer"),
            band: q(".bf-band"), banner: q(".bf-banner"), empty: q(".bf-empty"),
            sidebar: q(".bf-sidebar"), preview: q(".bf-preview"), previewNav: q(".bf-preview-nav"),
            splitSide: q(".bf-split-side"), splitPreview: q(".bf-split-preview"),
            count: q(".bf-status-count"), selection: q(".bf-status-selection"), message: q(".bf-status-message"),
            progress: q(".bf-progress"), progressText: q(".bf-progress-text"), progressFill: q(".bf-progress-fill"),
            index: q(".bf-status-index"), menu: q(".bf-context:not(.bf-sort-menu)"), sortMenu: q(".bf-sort-menu"),
            icons: q(".bf-icon-sheet"),
        };
        this.icons = new Map();
        for (const icon of this.el.icons.children) this.icons.set(Number(icon.dataset.kind), icon.firstElementChild);

        this.view = { layout: "list", list_scale: 20, grid_scale: 96, sort: "name", descending: false,
                      hidden: false, preview: true, preview_width: 360, sidebar_width: 200 };
        this.paths = new Paths("/");
        this.rootDir = "/";
        this.dir = null;
        this.listing = null;          // the folder's Entries
        this.entries = null;          // what is shown: the listing or search results
        this.order = new Int32Array(0);
        this.position = new Map();    // entry index -> place in `order`
        this.selected = new Set();    // paths
        this.anchor = null;           // path a Shift selection extends from
        this.focus = null;            // path of the focused item
        this.clipboard = null;
        this.pool = [];
        this.thumbs = new Thumbnails();
        this.thumbWanted = "";
        this.meshQueue = [];
        this.meshBusy = false;
        this.search = { gen: 0, query: "", active: false, timer: 0, results: null };
        this.completeGen = 0;
        this.completion = { items: [], base: "", active: -1 };
        this.previewGen = 0;
        this.previewTimer = 0;
        this.typeahead = { text: "", time: 0 };
        this.uploads = new Map();
        this.renaming = null;          // path of the item being renamed
        this.renameDone = null;        // ends that rename: renameDone(commit)
        this.maximized = false;
        this.frame = 0;

        // The whole page (a Bonito server serving just the explorer): fill the
        // window. Embedded (a BonitoAgents tab), the frame gives the height.
        const host = root.parentElement;
        if (host.parentElement?.parentElement === document.body) root.classList.add("bf-page");

        toJs.on(msg => this.receive(msg));
        // A closed dialog gives the keyboard back to the list.
        dialogOpen.on(open => { if (!open) this.el.scroller.focus({ preventScroll: true }); });
        this.wire();
        new ResizeObserver(() => this.schedule()).observe(this.el.scroller);
        this.send({ type: "ready" });
    }

    send(msg) { this.toJulia.notify(msg); }

    // ── Messages from Julia ───────────────────────────────────────────────────

    receive(msg) {
        switch (msg.type) {
            case "settings": return this.onSettings(msg);
            case "listing": return this.onListing(msg);
            case "thumbs": return this.onThumbs(msg.items);
            case "completion": return this.onCompletion(msg);
            case "search_results": return this.onSearchResults(msg);
            case "search_status": return this.onSearchStatus(msg);
            case "search_error": return this.onSearchError(msg);
            case "undo": return this.onUndo(msg);
            case "status": return this.status(msg.message);
            case "tools": return this.onTools(msg.message);
            case "error": return this.showError(msg.message);
            case "navigate_error": return this.onNavigateError(msg);
            case "progress": return this.onProgress(msg);
            case "upload_ack": return this.onUploadAck(msg);
            case "uploads_stopped": return this.stopUploads(msg.ids);
            case "download": return this.onDownload(msg);
            default: throw new Error(`BonitoFiles: unknown message type ${msg.type}`);
        }
    }

    onSettings(msg) {
        Object.assign(this.view, msg.view);
        this.paths = new Paths(msg.separator);
        this.rootDir = msg.root;
        this.applyView();
    }

    onListing(msg) {
        const same = msg.dir === this.dir;
        const listing = new Entries(msg, false, this.paths);
        this.listing = listing;
        if (!same) {
            this.dir = msg.dir;
            this.leaveSearch(false);
            this.markSidebar();
        }
        this.setButton("back", msg.can_back);
        this.setButton("forward", msg.can_forward);
        this.setButton("up", msg.can_up);
        if (document.activeElement !== this.el.pathInput) this.el.pathInput.value = this.dir;
        this.el.searchInput.placeholder = `Search ${this.paths.base(this.dir)} (regex)`;
        if (this.search.active) return this.render();
        this.show(listing, { keep: same && msg.keep, select: msg.select });
        // A page of its own starts with the list focused, like a new Explorer
        // window. Embedded, the page around it keeps its focus.
        if (this.root.classList.contains("bf-page") && !this.root.contains(document.activeElement))
            this.el.scroller.focus({ preventScroll: true });
        if (msg.rename) this.startRename(this.paths.join(this.dir, msg.rename));
    }

    // Show `entries`, keeping the selection by path when `keep`, else selecting
    // the names in `select` (or nothing, with the first item focused).
    show(entries, { keep = false, select = null } = {}) {
        const scrollTop = this.el.scroller.scrollTop;
        this.entries = entries;
        this.resort();
        if (keep) {
            for (const p of [...this.selected]) if (!entries.index.has(p)) this.selected.delete(p);
            if (this.focus !== null && !entries.index.has(this.focus)) this.focus = null;
        } else {
            this.selected.clear();
            this.anchor = this.focus = null;
            if (select && select.length) {
                for (const name of select) {
                    const p = entries.search ? name : this.paths.join(entries.dir, name);
                    if (entries.index.has(p)) this.selected.add(p);
                }
                this.focus = this.anchor = this.selected.values().next().value ?? null;
            }
        }
        if (this.focus === null && this.order.length) this.focus = entries.paths[this.order[0]];
        this.el.scroller.scrollTop = keep ? scrollTop : 0;
        this.root.classList.toggle("bf-searching", entries.search);
        this.render();
        if (!keep && this.focus !== null) this.scrollTo(this.focus);
        this.selectionChanged();
    }

    // ── Sorting ───────────────────────────────────────────────────────────────

    resort() {
        const e = this.entries;
        if (!e) return;
        const hidden = this.view.hidden;
        const idx = [];
        for (let i = 0; i < e.length; i++) if (hidden || !(e.flags[i] & FLAG_HIDDEN)) idx.push(i);
        const by = this.view.sort, sign = this.view.descending ? -1 : 1;
        const names = e.names;
        const byName = (a, b) => collator.compare(names[a], names[b]);
        let cmp;
        if (by === "mtime") cmp = (a, b) => (e.mtimes[a] - e.mtimes[b]) || byName(a, b);
        else if (by === "size") cmp = (a, b) => (e.sizes[a] - e.sizes[b]) || byName(a, b);
        else if (by === "type") {
            const types = idx.map(i => e.typeName(i)), t = new Map(idx.map((i, k) => [i, types[k]]));
            cmp = (a, b) => collator.compare(t.get(a), t.get(b)) || byName(a, b);
        } else if (by === "dir" && e.search) cmp = (a, b) => collator.compare(e.dirOf(a), e.dirOf(b)) || byName(a, b);
        else cmp = byName;
        // Folders first, whichever the order.
        idx.sort((a, b) => ((e.kinds[b] === KIND.FOLDER) - (e.kinds[a] === KIND.FOLDER)) || sign * cmp(a, b));
        this.order = Int32Array.from(idx);
        this.position = new Map();
        for (let k = 0; k < idx.length; k++) this.position.set(idx[k], k);
        for (const col of this.el.header.children) {
            col.classList.toggle("bf-sorted", col.dataset.sort === by);
            col.classList.toggle("bf-desc", col.dataset.sort === by && this.view.descending);
        }
    }

    // ── Geometry and drawing ──────────────────────────────────────────────────

    scale() { return this.view.layout === "grid" ? this.view.grid_scale : this.view.list_scale; }

    metrics() {
        const width = this.el.scroller.clientWidth;
        const s = this.scale();
        if (this.view.layout === "grid") {
            const w = s + 28, h = s + 46;
            const cols = Math.max(1, Math.floor(width / w));
            return { grid: true, cols, w: width / cols, h, rows: Math.ceil(this.order.length / cols) };
        }
        return { grid: false, cols: 1, w: width, h: Math.max(s, 16) + 8, rows: this.order.length };
    }

    schedule() {
        if (!this.frame) this.frame = requestAnimationFrame(() => { this.frame = 0; this.render(); });
    }

    render() {
        const m = this.metrics();
        const sc = this.el.scroller;
        this.el.sizer.style.height = `${m.rows * m.h}px`;
        sc.style.setProperty("--bf-cell-w", `${m.w}px`);
        sc.style.setProperty("--bf-cell-h", `${m.h}px`);
        // The header's columns end where the rows' do: before the scrollbar.
        this.root.style.setProperty("--bf-scrollbar", `${sc.offsetWidth - sc.clientWidth}px`);
        const top = sc.scrollTop, height = sc.clientHeight;
        const first = Math.max(0, Math.floor(top / m.h) - 2);
        const last = Math.min(m.rows, Math.ceil((top + height) / m.h) + 2);
        const from = first * m.cols, to = Math.min(this.order.length, last * m.cols);
        const needed = Math.max(0, to - from);
        while (this.pool.length < needed) this.pool.push(this.makeCell());
        const e = this.entries;
        for (let k = 0; k < this.pool.length; k++) {
            const cell = this.pool[k];
            const pos = from + k;
            if (k >= needed || !e) { cell.hidden = true; cell.entry = -1; continue; }
            cell.hidden = false;
            const i = this.order[pos];
            const row = Math.floor(pos / m.cols), col = pos % m.cols;
            cell.style.transform = `translate(${col * m.w}px, ${row * m.h}px)`;
            this.fillCell(cell, i, m);
        }
        this.el.empty.textContent = !e ? "" : this.order.length ? "" :
            this.search.active ? "No matches" : "This folder is empty";
        this.updateStatus();
        this.requestThumbnails(from, to);
    }

    makeCell() {
        const cell = document.createElement("div");
        cell.className = "bf-cell";
        cell.draggable = true;
        cell.setAttribute("role", "option");
        for (const c of ["name", "dir", "mtime", "type", "size"]) {
            const span = document.createElement("span");
            span.className = `bf-col bf-col-${c}`;
            cell.appendChild(span);
        }
        // The name column: the icon (or thumbnail) and the name.
        const icon = document.createElement("span");
        icon.className = "bf-icon";
        const img = document.createElement("img");
        img.className = "bf-thumb";
        img.draggable = false;
        img.decoding = "async";
        icon.appendChild(img);
        const label = document.createElement("span");
        label.className = "bf-label";
        cell.children[0].append(icon, label);
        cell.parts = { icon, img, svg: null, name: label, dir: cell.children[1],
                       mtime: cell.children[2], type: cell.children[3], size: cell.children[4] };
        cell.entry = -1;
        cell.shown = null;
        this.el.scroller.appendChild(cell);
        return cell;
    }

    fillCell(cell, i, m) {
        const e = this.entries, p = cell.parts, path = e.paths[i];
        // The cell being renamed keeps its field; a cell scrolled away from
        // the item being renamed finishes the rename first, like a blur.
        const renaming = this.renaming !== null && cell.dataset.path === this.renaming;
        if (renaming && path !== this.renaming) this.renameDone(true);
        else if (renaming) { cell.entry = i; cell.shown = e; }
        if (cell.entry !== i || cell.shown !== e) {
            cell.entry = i;
            cell.shown = e;
            cell.dataset.path = path;
            const kind = e.kinds[i];
            if (p.svg) p.svg.remove();
            p.svg = this.icons.get(kind).cloneNode(true);
            p.svg.classList.add("bf-kind", `bf-kind-${kind}`);
            p.icon.insertBefore(p.svg, p.img);
            p.name.textContent = e.names[i];
            p.name.title = e.names[i];
            // A match's folder, from the folder searched.
            const where = e.search ? e.dirOf(i) : "";
            p.dir.textContent = e.search ? this.paths.relative(where, e.scope) : "";
            p.dir.title = where;
            p.mtime.textContent = formatTime(e.mtimes[i]);
            p.type.textContent = e.typeName(i);
            p.size.textContent = kind === KIND.FOLDER ? "" : formatSize(e.sizes[i]);
            cell.classList.toggle("bf-link", !!(e.flags[i] & FLAG_LINK));
            cell.classList.toggle("bf-broken", !!(e.flags[i] & FLAG_BROKEN));
            cell.classList.toggle("bf-hidden-file", !!(e.flags[i] & FLAG_HIDDEN));
            // The picture of the item this cell showed before goes with it.
            cell.thumb = null;
            p.img.removeAttribute("src");
            p.icon.classList.remove("bf-has-thumb");
        }
        cell.classList.toggle("bf-selected", this.selected.has(path));
        cell.classList.toggle("bf-focused", this.focus === path);
        cell.classList.toggle("bf-cut", !!(this.clipboard && this.clipboard.cut && this.clipboard.set.has(path)));
        const url = this.thumbnailFor(i);
        if (url !== cell.thumb) {
            cell.thumb = url;
            if (url) p.img.src = url;
            else p.img.removeAttribute("src");
            p.icon.classList.toggle("bf-has-thumb", !!url);
        }
    }

    // ── Thumbnails ────────────────────────────────────────────────────────────

    thumbnailPixels() {
        const s = this.scale();
        return this.view.layout === "list" && s < 28 ? 0 : Math.round(s * (window.devicePixelRatio || 1));
    }

    thumbnailKey(i) {
        const e = this.entries, px = this.thumbnailPixels();
        if (!px || !THUMBNAILED.has(e.kinds[i]) || (e.flags[i] & FLAG_BROKEN)) return null;
        if (e.kinds[i] === KIND.MESH && e.sizes[i] > MESH_THUMBNAIL_BYTES) return null;
        const version = `${e.paths[i]}|${e.mtimes[i]}`;
        return { key: `${version}|${thumbnailStep(px)}`, version, px };
    }

    thumbnailFor(i) {
        const k = this.thumbnailKey(i);
        if (!k) return null;
        return this.thumbs.get(k.key) ?? this.thumbs.latest.get(k.version) ?? null;
    }

    // Ask for the thumbnails of the cells on screen that have none. The list
    // replaces whatever Julia still had queued, so scrolling past a thousand
    // photos makes the ones in view, not the thousand.
    requestThumbnails(from, to) {
        const e = this.entries;
        if (!e) return;
        const items = [];
        for (let pos = from; pos < to; pos++) {
            const i = this.order[pos];
            const k = this.thumbnailKey(i);
            if (!k || this.thumbs.get(k.key) || this.thumbs.none.has(k.key) || this.thumbs.waiting.has(k.key) || this.meshQueue.some(m => m.key === k.key)) continue;
            items.push([e.paths[i], k.px, k.key]);
        }
        const wanted = items.map(x => x[2]).join("\n");
        if (wanted === this.thumbWanted) return;
        this.thumbWanted = wanted;
        clearTimeout(this.thumbTimer);
        this.thumbTimer = setTimeout(() => this.send({ type: "thumbs", items }), 40);
    }

    onThumbs(items) {
        for (const item of items) {
            if (item.mime === "browser") {
                this.meshQueue.push(item);
                continue;
            }
            if (item.mime === "waiting") { this.thumbs.waiting.add(item.key); continue; }
            if (!item.mime) { this.thumbs.none.add(item.key); continue; }
            // A Uint8Array from the wire can be a view into a larger buffer.
            const data = item.data.slice();
            this.thumbs.put(item.key, versionOf(item.key), new Blob([data], { type: item.mime }));
        }
        this.thumbWanted = "";
        this.renderMeshes();
        this.schedule();
    }

    onTools(message) {
        if (message || this.toolsMessage) this.status(message);
        this.toolsMessage = message;
        if (message) return;
        this.thumbs.waiting.clear();
        this.thumbWanted = "";
        this.schedule();
    }

    // 3D models: rendered here, one at a time, on a hidden canvas, and the
    // picture sent to Julia's cache.
    async renderMeshes() {
        if (this.meshBusy) return;
        this.meshBusy = true;
        while (this.meshQueue.length) {
            const item = this.meshQueue.shift();
            const [path, , step] = splitKey(item.key);
            const mesh = await import(this.meshUrl);
            let blob;
            try {
                blob = await mesh.render_thumbnail(item.url, item.format, item.refs, Number(step));
            } catch (err) {
                // A model that doesn't load keeps its icon; Julia keeps the
                // reason, so it isn't loaded again on every visit.
                this.thumbs.none.add(item.key);
                this.send({ type: "thumb_rendered", path, px: Number(step), mime: "", reason: err.message });
                continue;
            }
            this.thumbs.put(item.key, versionOf(item.key), blob);
            const data = new Uint8Array(await blob.arrayBuffer());
            this.send({ type: "thumb_rendered", path, px: Number(step), mime: "image/png", data });
            this.schedule();
        }
        this.meshBusy = false;
    }

    // ── Selection ─────────────────────────────────────────────────────────────

    pathAt(pos) { return this.entries.paths[this.order[pos]]; }
    posOf(path) {
        const i = this.entries?.index.get(path);
        return i === undefined ? -1 : this.position.get(i) ?? -1;
    }

    select(path, { ctrl = false, shift = false } = {}) {
        if (shift && this.anchor !== null && this.posOf(this.anchor) >= 0) {
            const a = this.posOf(this.anchor), b = this.posOf(path);
            if (!ctrl) this.selected.clear();
            for (let k = Math.min(a, b); k <= Math.max(a, b); k++) this.selected.add(this.pathAt(k));
        } else if (ctrl) {
            if (this.selected.has(path)) this.selected.delete(path); else this.selected.add(path);
            this.anchor = path;
        } else {
            this.selected.clear();
            this.selected.add(path);
            this.anchor = path;
        }
        this.focus = path;
        this.render();
        this.selectionChanged();
    }

    selectAll() {
        for (let k = 0; k < this.order.length; k++) this.selected.add(this.pathAt(k));
        this.render();
        this.selectionChanged();
    }

    clearSelection() {
        if (!this.selected.size) return;
        this.selected.clear();
        this.render();
        this.selectionChanged();
    }

    // In display order.
    selection() {
        return [...this.selected].sort((a, b) => this.posOf(a) - this.posOf(b));
    }

    selectionChanged() {
        this.updateStatus();
        clearTimeout(this.previewTimer);
        this.previewTimer = setTimeout(() => this.requestPreview(), 120);
    }

    requestPreview() {
        if (!this.view.preview && !this.maximized) return;
        const paths = this.selection().slice(0, 2000);
        this.send({ type: "preview", paths, gen: ++this.previewGen });
    }

    // Move the focus to `pos`, selecting as the keys say.
    moveTo(pos, ev) {
        if (!this.order.length) return;
        pos = Math.max(0, Math.min(this.order.length - 1, pos));
        const path = this.pathAt(pos);
        if (ev.ctrlKey && !ev.shiftKey) {
            this.focus = path;
            this.render();
        } else {
            this.select(path, { shift: ev.shiftKey, ctrl: ev.ctrlKey && ev.shiftKey });
        }
        this.scrollTo(path);
        if (this.maximized) this.requestPreview();
    }

    scrollTo(path) {
        const pos = this.posOf(path);
        if (pos < 0) return;
        const m = this.metrics(), sc = this.el.scroller;
        const y = Math.floor(pos / m.cols) * m.h;
        if (y < sc.scrollTop) sc.scrollTop = y;
        else if (y + m.h > sc.scrollTop + sc.clientHeight) sc.scrollTop = y + m.h - sc.clientHeight;
        this.schedule();
    }

    // ── Opening ───────────────────────────────────────────────────────────────

    navigate(path, select) { this.send({ type: "navigate", path, select }); }

    open(path) {
        const i = this.entries.index.get(path);
        if (i === undefined) return;
        if (this.entries.isFolder(i)) return this.navigate(path);
        if (this.entries.search) {
            // A search result opens where it is, selected.
            this.leaveSearch(true);
            return this.navigate(this.paths.dir(path), [this.paths.base(path)]);
        }
        this.select(path);
        // A page around the explorer can open the file its own way: it cancels
        // this event.
        const ask = new CustomEvent("bonitofiles:open", {
            bubbles: true, cancelable: true, detail: { path, kind: KIND_IDS[this.entries.kinds[i]] } });
        if (this.root.dispatchEvent(ask)) this.maximize(true);
    }

    maximize(on) {
        this.maximized = on;
        this.root.classList.toggle("bf-maximized", on);
        this.requestPreview();
    }

    // ── Search ────────────────────────────────────────────────────────────────

    onSearchInput() {
        clearTimeout(this.search.timer);
        const query = this.el.searchInput.value;
        if (!query) return this.leaveSearch(true);
        this.search.timer = setTimeout(() => {
            this.search.query = query;
            this.search.active = true;
            this.el.searchInput.classList.remove("bf-invalid");
            this.banner(`Searching ${this.dir} for /${query}/ …`);
            this.send({ type: "search", query, scope: this.dir, gen: ++this.search.gen });
        }, 180);
    }

    onSearchResults(msg) {
        if (msg.gen !== this.search.gen || !this.search.active) return;
        const entries = new Entries(msg, true, this.paths);
        entries.scope = msg.scope;
        this.search.results = entries;
        const shown = entries.length < msg.total ? ` (showing the first ${entries.length.toLocaleString()})` : "";
        const where = msg.source === "walk" ? "searched just now" :
            `index from ${ago(msg.age)}${msg.indexing ? ", being refreshed" : ""}`;
        const matches = msg.total === 1 ? "1 match" : `${msg.total.toLocaleString()} matches`;
        this.banner(`${matches} for /${msg.query}/ in ${msg.scope}${shown} · ${where}`);
        this.show(entries, { keep: this.entries?.search });
    }

    onSearchStatus(msg) {
        if (msg.gen !== this.search.gen) return;
        this.banner(`Indexing ${this.rootDir === "/" ? this.paths.base("/") : this.rootDir} for the first search: ${msg.found.toLocaleString()} entries so far… results show when it is done.`);
        this.show(new Entries({ names: [], kinds: new Uint8Array(0), flags: new Uint8Array(0), sizes: new Float64Array(0),
                                mtimes: new Float64Array(0), dirs: [], dir_ids: new Int32Array(0) }, true, this.paths));
        clearTimeout(this.search.poll);
        // The count goes up while the walk runs; the results replace this.
        this.search.poll = setTimeout(() => {
            if (this.search.active && msg.gen === this.search.gen)
                this.send({ type: "search", query: this.search.query, scope: this.dir, gen: this.search.gen });
        }, 1000);
    }

    onSearchError(msg) {
        if (msg.gen !== this.search.gen) return;
        this.el.searchInput.classList.add("bf-invalid");
        this.banner(`Not a valid regex: ${msg.message}`, true);
    }

    leaveSearch(show) {
        clearTimeout(this.search.timer);
        clearTimeout(this.search.poll);
        if (!this.search.active && !this.el.searchInput.value) return;
        this.el.searchInput.value = "";
        this.el.searchInput.classList.remove("bf-invalid");
        this.search.active = false;
        this.search.results = null;
        this.send({ type: "search_cancel", gen: ++this.search.gen });
        this.banner("");
        if (show && this.listing) this.show(this.listing);
    }

    banner(text, error = false) {
        this.el.banner.textContent = text;
        this.el.banner.hidden = !text;
        this.el.banner.classList.toggle("bf-banner-error", error);
    }

    // ── Path bar ──────────────────────────────────────────────────────────────

    onPathInput() {
        const text = this.el.pathInput.value;
        clearTimeout(this.completeTimer);
        this.completeTimer = setTimeout(() => this.send({ type: "complete", text, gen: ++this.completeGen }), 60);
    }

    onCompletion(msg) {
        if (msg.gen !== this.completeGen || document.activeElement !== this.el.pathInput) return;
        this.completion = { items: msg.items, base: msg.base, active: -1 };
        const list = this.el.complete;
        list.replaceChildren(...msg.items.map((item, k) => {
            const row = document.createElement("div");
            row.className = "bf-complete-item";
            row.dataset.k = k;
            row.setAttribute("role", "option");
            const icon = this.icons.get(item.folder ? KIND.FOLDER : KIND.OTHER).cloneNode(true);
            icon.classList.add("bf-kind", `bf-kind-${item.folder ? 0 : 1}`);
            const name = document.createElement("span");
            name.textContent = item.name;
            row.append(icon, name);
            return row;
        }));
        list.hidden = !msg.items.length;
    }

    completionText(k) {
        const item = this.completion.items[k];
        return this.completion.base + item.name + (item.folder ? this.paths.separator : "");
    }

    highlightCompletion(k) {
        const rows = this.el.complete.children;
        if (!rows.length) return;
        k = (k + rows.length) % rows.length;
        this.completion.active = k;
        for (const r of rows) r.classList.toggle("bf-active", Number(r.dataset.k) === k);
        rows[k].scrollIntoView({ block: "nearest" });
    }

    acceptCompletion(k) {
        this.el.pathInput.value = this.completionText(k);
        this.closeCompletion();
        this.onPathInput();
    }

    closeCompletion() {
        this.el.complete.hidden = true;
        this.el.complete.replaceChildren();
        this.completion = { items: [], base: "", active: -1 };
    }

    onPathKey(ev) {
        const open = !this.el.complete.hidden;
        if (ev.key === "ArrowDown" && open) { this.highlightCompletion(this.completion.active + 1); }
        else if (ev.key === "ArrowUp" && open) { this.highlightCompletion(this.completion.active - 1); }
        else if (ev.key === "Tab" && open && !ev.shiftKey) { this.acceptCompletion(Math.max(0, this.completion.active)); }
        else if (ev.key === "Enter") {
            const text = open && this.completion.active >= 0 ? this.completionText(this.completion.active) : this.el.pathInput.value;
            this.closeCompletion();
            this.leaveSearch(false);
            this.navigate(text);
            this.el.scroller.focus();
        } else if (ev.key === "Escape") {
            if (open) this.closeCompletion();
            else { this.el.pathInput.value = this.dir; this.el.scroller.focus(); }
        } else return;
        ev.preventDefault();
        ev.stopPropagation();
    }

    onNavigateError(msg) {
        this.showError(msg.message);
        if (document.activeElement === this.el.pathInput) this.el.pathInput.select();
    }

    // ── Changing files ────────────────────────────────────────────────────────

    act(action, target) {
        const sel = target ?? this.selection();
        switch (action) {
            case "back": case "forward": case "up": case "refresh": case "undo": case "redo": case "new_folder":
                return this.send({ type: action });
            case "open": return sel.length === 1 && this.open(sel[0]);
            case "download": return sel.length === 1 && this.send({ type: "download", path: sel[0] });
            case "cut": case "copy": return sel.length && this.send({ type: "clipboard", paths: sel, cut: action === "cut" });
            case "paste": return this.send({ type: "paste", dest: this.dir });
            case "copy_path": return this.copyText((sel.length ? sel : [this.dir]).join("\n"));
            case "rename": return sel.length && this.startRename(this.focus && this.selected.has(this.focus) ? this.focus : sel[0]);
            case "trash": return sel.length && this.send({ type: "trash", paths: sel });
            case "delete": return sel.length && this.send({ type: "confirm_delete", paths: sel });
            case "pin": return this.send({ type: "pin", paths: sel });
            case "unpin": return this.send({ type: "unpin", paths: sel });
            case "properties": return this.send({ type: "properties", paths: sel });
            case "select_all": return this.selectAll();
            case "cancel": this.cancelUploads(); return this.send({ type: "cancel" });
            case "hidden": return this.setView("hidden", !this.view.hidden);
            case "preview": return this.setView("preview", !this.view.preview);
            case "list": case "grid": return this.setView("layout", action);
            case "sort_menu": return this.openSortMenu();
            default: throw new Error(`BonitoFiles: unknown action ${action}`);
        }
    }

    copyText(text) {
        navigator.clipboard.writeText(text).then(
            () => this.status("Copied the path"),
            err => this.showError(`Couldn't copy to the clipboard: ${err.message}`));
    }

    onUndo(msg) {
        this.setButton("undo", !!msg.undo, msg.undo ? `Undo ${msg.undo} (Ctrl+Z)` : "Undo (Ctrl+Z)");
        this.setButton("redo", !!msg.redo, msg.redo ? `Redo ${msg.redo} (Ctrl+Y)` : "Redo (Ctrl+Y)");
        this.clipboard = msg.clipboard ? { cut: msg.clipboard.cut, set: new Set(msg.clipboard.paths) } : null;
        this.setButton("paste", !!this.clipboard);
        this.render();
    }

    setButton(action, enabled, title) {
        for (const b of this.root.querySelectorAll(`button[data-action="${action}"]`)) {
            b.disabled = !enabled;
            if (title) b.title = title;
        }
    }

    // Inline rename, like Windows: the name without its extension selected,
    // Enter or leaving the field renames, Escape keeps the old name.
    startRename(path) {
        if (this.renaming) return;
        if (this.posOf(path) < 0) return;
        this.select(path);
        this.scrollTo(path);
        this.render();
        const cell = this.pool.find(c => !c.hidden && c.dataset.path === path);
        if (!cell) return;
        const input = document.createElement("input");
        input.className = "bf-rename";
        input.value = this.paths.base(path);
        input.spellcheck = false;
        cell.parts.name.replaceChildren(input);
        cell.classList.add("bf-renaming");
        const name = input.value, dot = name.lastIndexOf(".");
        input.focus();
        input.setSelectionRange(0, dot > 0 && !this.entries.isFolder(this.entries.index.get(path)) ? dot : name.length);
        const finish = commit => {
            if (this.renaming !== path) return;
            this.renaming = null;
            this.renameDone = null;
            cell.classList.remove("bf-renaming");
            const to = input.value.trim();
            cell.parts.name.textContent = this.paths.base(path);
            if (commit && to && to !== this.paths.base(path)) this.send({ type: "rename", path, name: to });
            this.el.scroller.focus();
        };
        this.renaming = path;
        this.renameDone = finish;
        input.addEventListener("keydown", ev => {
            ev.stopPropagation();
            if (ev.key === "Enter") { ev.preventDefault(); finish(true); }
            else if (ev.key === "Escape") { ev.preventDefault(); finish(false); }
        });
        input.addEventListener("blur", () => finish(true));
        for (const t of ["pointerdown", "click", "dblclick", "dragstart"]) input.addEventListener(t, ev => ev.stopPropagation());
    }

    // ── View settings ─────────────────────────────────────────────────────────

    setView(key, value) {
        this.view[key] = value;
        this.send({ type: "view", key, value });
        this.applyView();
        if (key === "preview" && value) this.requestPreview();
    }

    applyView() {
        const v = this.view, r = this.root;
        r.classList.toggle("bf-layout-grid", v.layout === "grid");
        r.classList.toggle("bf-layout-list", v.layout === "list");
        r.classList.toggle("bf-no-preview", !v.preview);
        r.style.setProperty("--bf-scale", `${this.scale()}px`);
        r.style.setProperty("--bf-preview-width", `${v.preview_width}px`);
        r.style.setProperty("--bf-sidebar-width", `${v.sidebar_width}px`);
        const [lo, hi] = SCALES[v.layout];
        Object.assign(this.el.scale, { min: lo, max: hi, value: this.scale() });
        for (const [action, on] of [["list", v.layout === "list"], ["grid", v.layout === "grid"],
                                    ["hidden", v.hidden], ["preview", v.preview]])
            for (const b of this.root.querySelectorAll(`button[data-action="${action}"]`)) b.classList.toggle("bf-on", on);
        this.resort();
        this.render();
    }

    setScale(s, anchorPath) {
        const [lo, hi] = SCALES[this.view.layout];
        s = Math.round(Math.max(lo, Math.min(hi, s)));
        const key = this.view.layout === "grid" ? "grid_scale" : "list_scale";
        if (s === this.view[key]) return;
        this.view[key] = s;
        clearTimeout(this.scaleTimer);
        this.scaleTimer = setTimeout(() => this.send({ type: "view", key, value: s }), 300);
        this.applyView();
        if (anchorPath) this.scrollTo(anchorPath);
    }

    openSortMenu() {
        const menu = this.el.sortMenu;
        for (const item of menu.querySelectorAll("[data-sort]")) item.classList.toggle("bf-checked", item.dataset.sort === this.view.sort);
        for (const item of menu.querySelectorAll("[data-order]"))
            item.classList.toggle("bf-checked", (item.dataset.order === "desc") === this.view.descending);
        const b = this.root.querySelector('button[data-action="sort_menu"]').getBoundingClientRect();
        this.openMenu(menu, b.left, b.bottom);
    }

    // ── Status bar ────────────────────────────────────────────────────────────

    updateStatus() {
        const n = this.order.length;
        this.el.count.textContent = this.entries ? countLabel(n) : "";
        const sel = this.selected;
        if (!sel.size) { this.el.selection.textContent = ""; return; }
        let bytes = 0, files = 0;
        if (sel.size <= 100000) for (const p of sel) {
            const i = this.entries.index.get(p);
            if (i !== undefined && !this.entries.isFolder(i)) { bytes += this.entries.sizes[i]; files++; }
        }
        this.el.selection.textContent = `${countLabel(sel.size)} selected${files ? " · " + formatSize(bytes) : ""}`;
    }

    status(text) { this.el.message.textContent = text ?? ""; }

    // Errors stay until dismissed: a message that vanishes on a timer is one
    // the user may never have read.
    showError(text) {
        const card = document.createElement("div");
        card.className = "bf-error";
        const span = document.createElement("span");
        span.textContent = text;
        const close = document.createElement("button");
        close.className = "bw-btn bw-btn-ghost bw-btn-sm";
        close.textContent = "✕";
        close.title = "Dismiss";
        close.addEventListener("click", () => card.remove());
        card.append(span, close);
        this.el.content.prepend(card);
    }

    onProgress(msg) {
        if (msg.done) { this.el.progress.hidden = true; return; }
        this.el.progress.hidden = false;
        const frac = msg.total > 0 ? Math.min(1, msg.done / msg.total) : 0;
        this.el.progressText.textContent = `${msg.title} · ${formatSize(msg.done)}${msg.total ? " of " + formatSize(msg.total) : ""}`;
        this.el.progressText.title = msg.current;
        this.el.progressFill.style.width = `${(frac * 100).toFixed(1)}%`;
    }

    onDownload(msg) {
        const a = document.createElement("a");
        a.href = msg.url;
        a.download = msg.name;
        a.hidden = true;
        this.root.appendChild(a);
        a.click();
        a.remove();
    }

    // ── Uploads (files dropped from this computer) ────────────────────────────

    // One drop is one message: Julia makes its files one undo step.
    upload(files, dest) {
        const started = files.map(file => {
            const id = Math.random().toString(36).slice(2);
            this.uploads.set(id, { id, file, offset: 0 });
            return { id, name: file.name, size: file.size };
        });
        this.send({ type: "upload_start", dest, files: started });
        this.updateUploads();
    }

    stopUploads(ids) {
        for (const id of ids) this.uploads.delete(id);
        this.updateUploads();
    }

    cancelUploads() {
        const ids = [...this.uploads.keys()];
        for (const id of ids) this.send({ type: "upload_abort", id });
        this.stopUploads(ids);
    }

    // Each acknowledged piece sends the next: Julia's pace is the browser's.
    async onUploadAck(msg) {
        const u = this.uploads.get(msg.id);
        if (!u) return;
        if (u.offset >= u.file.size) {
            this.uploads.delete(msg.id);
            this.send({ type: "upload_end", id: msg.id });
            this.updateUploads();
            return;
        }
        const piece = u.file.slice(u.offset, u.offset + UPLOAD_CHUNK);
        u.offset += piece.size;
        const data = new Uint8Array(await piece.arrayBuffer());
        if (this.uploads.get(msg.id) !== u) return;    // cancelled while reading
        this.send({ type: "upload_chunk", id: msg.id, data });
        this.updateUploads();
    }

    updateUploads() {
        if (!this.uploads.size) { this.el.progress.hidden = true; return; }
        let total = 0, done = 0;
        for (const u of this.uploads.values()) { total += u.file.size; done += u.offset; }
        this.onProgress({ title: `Uploading ${countLabel(this.uploads.size)}`, total, done, current: "" });
    }

    // ── Menus ─────────────────────────────────────────────────────────────────

    openMenu(menu, x, y) {
        this.closeMenus();
        menu.classList.add("bf-open");
        const r = this.root.getBoundingClientRect(), w = menu.offsetWidth, h = menu.offsetHeight;
        menu.style.left = `${Math.max(0, Math.min(x, r.right - w - 4) - r.left)}px`;
        menu.style.top = `${Math.max(0, (y + h > r.bottom ? y - h : y) - r.top)}px`;
        this.menuAbort = new AbortController();
        const signal = this.menuAbort.signal;
        document.addEventListener("pointerdown", ev => { if (!menu.contains(ev.target)) this.closeMenus(); },
                                  { capture: true, signal });
        document.addEventListener("keydown", ev => {
            if (ev.key === "Escape") { ev.preventDefault(); this.closeMenus(); this.el.scroller.focus(); }
        }, { capture: true, signal });
    }

    closeMenus() {
        this.menuAbort?.abort();
        this.menuAbort = null;
        this.el.menu.classList.remove("bf-open");
        this.el.sortMenu.classList.remove("bf-open");
    }

    // The context menu for `target` paths (the selection, a sidebar folder, or
    // nothing: the folder's background). Items show where their condition holds.
    contextMenu(x, y, target, sidebarGroup) {
        const e = this.entries;
        const sel = target;
        const folders = sel.length > 0 && sel.every(p => {
            const i = e?.index.get(p);
            return sidebarGroup || (i !== undefined && e.isFolder(i));
        });
        const holds = new Set([""]);
        if (sel.length === 1) holds.add("one");
        if (sel.length) holds.add("some"); else holds.add("none");
        if (sel.length === 1 && !folders) holds.add("file");
        if (folders && sidebarGroup !== "favorites") holds.add("folders");
        if (sidebarGroup === "favorites") holds.add("pinned");
        if (this.clipboard) holds.add("clipboard");
        const menu = this.el.menu;
        let prevSep = true;
        const items = [...menu.children];
        for (const item of items) {
            const sep = item.classList.contains("bw-menu-sep");
            const show = holds.has(item.dataset.when ?? "") && !(sep && prevSep);
            item.hidden = !show;
            if (show) prevSep = sep;
        }
        for (let k = items.length - 1; k >= 0 && (items[k].hidden || items[k].classList.contains("bw-menu-sep")); k--) items[k].hidden = true;
        this.menuTarget = sel;
        this.openMenu(menu, x, y);
    }

    // ── Wiring ────────────────────────────────────────────────────────────────

    wire() {
        const sc = this.el.scroller, root = this.root;
        sc.addEventListener("scroll", () => this.schedule(), { passive: true });
        this.el.banner.hidden = true;
        this.el.band.hidden = true;
        this.el.complete.hidden = true;
        this.el.progress.hidden = true;

        root.addEventListener("click", ev => {
            const b = ev.target.closest("button[data-action]");
            if (!b || !root.contains(b) || b.closest(".bf-pv")) return;
            ev.stopPropagation();
            this.act(b.dataset.action);
        });
        this.el.scale.addEventListener("input", () => this.setScale(Number(this.el.scale.value), this.focus));

        // Menus
        this.el.menu.addEventListener("click", ev => {
            const item = ev.target.closest(".bw-menu-item");
            if (!item) return;
            this.closeMenus();
            this.act(item.dataset.action, this.menuTarget);
            this.el.scroller.focus();
        });
        this.el.sortMenu.addEventListener("click", ev => {
            const item = ev.target.closest(".bw-menu-item");
            if (!item) return;
            this.closeMenus();
            if (item.dataset.sort) this.setView("sort", item.dataset.sort);
            else this.setView("descending", item.dataset.order === "desc");
        });
        this.el.header.addEventListener("click", ev => {
            const col = ev.target.closest("[data-sort]");
            if (!col) return;
            if (col.dataset.sort === this.view.sort) this.setView("descending", !this.view.descending);
            else { this.view.descending = false; this.setView("sort", col.dataset.sort); }
        });

        // Path bar
        const pi = this.el.pathInput;
        pi.addEventListener("focus", () => pi.select());
        pi.addEventListener("input", () => this.onPathInput());
        pi.addEventListener("keydown", ev => this.onPathKey(ev));
        pi.addEventListener("blur", () => setTimeout(() => {
            if (document.activeElement === pi) return;
            this.closeCompletion();
            if (this.dir) pi.value = this.dir;
        }, 150));
        this.el.complete.addEventListener("pointerdown", ev => {
            const row = ev.target.closest(".bf-complete-item");
            if (!row) return;
            ev.preventDefault();
            this.acceptCompletion(Number(row.dataset.k));
        });

        // Search
        const si = this.el.searchInput;
        si.addEventListener("input", () => this.onSearchInput());
        si.addEventListener("keydown", ev => {
            if (ev.key === "Escape") { this.leaveSearch(true); sc.focus(); }
            else if (ev.key === "Enter" || ev.key === "ArrowDown") { sc.focus(); }
            else return;
            ev.preventDefault();
            ev.stopPropagation();
        });

        // Items: pointer
        sc.addEventListener("pointerdown", ev => this.onPointerDown(ev));
        sc.addEventListener("click", ev => this.onClick(ev));
        sc.addEventListener("dblclick", ev => {
            const cell = ev.target.closest(".bf-cell");
            if (cell) this.open(cell.dataset.path);
        });
        sc.addEventListener("contextmenu", ev => {
            ev.preventDefault();
            const cell = ev.target.closest(".bf-cell");
            if (cell && !this.selected.has(cell.dataset.path)) this.select(cell.dataset.path);
            if (!cell) this.clearSelection();
            this.contextMenu(ev.clientX, ev.clientY, cell ? this.selection() : []);
        });
        sc.addEventListener("wheel", ev => {
            if (!ev.ctrlKey) return;
            ev.preventDefault();
            const factor = Math.exp(-ev.deltaY * 0.002);
            this.setScale(this.scale() * factor, this.focus);
        }, { passive: false });

        // Keyboard: on the explorer, not the page.
        root.addEventListener("keydown", ev => this.onKey(ev));

        // Drag and drop
        sc.addEventListener("dragstart", ev => this.onDragStart(ev));
        sc.addEventListener("dragend", () => { this.dragging = null; this.markDrop(null); });
        for (const area of [sc, this.el.sidebar]) {
            area.addEventListener("dragover", ev => this.onDragOver(ev));
            area.addEventListener("dragleave", ev => { if (!area.contains(ev.relatedTarget)) this.markDrop(null); });
            area.addEventListener("drop", ev => this.onDrop(ev));
        }

        // Sidebar
        const side = this.el.sidebar;
        side.addEventListener("click", ev => {
            const item = ev.target.closest(".bf-side-item");
            if (!item) return;
            this.leaveSearch(false);
            this.navigate(item.dataset.path);
        });
        side.addEventListener("contextmenu", ev => {
            const item = ev.target.closest(".bf-side-item");
            if (!item) return;
            ev.preventDefault();
            this.contextMenu(ev.clientX, ev.clientY, [item.dataset.path], item.dataset.group);
        });
        side.addEventListener("dragstart", ev => {
            const item = ev.target.closest(".bf-side-item");
            if (!item) return;
            this.dragging = { pin: item.dataset.path, paths: [item.dataset.path] };
            ev.dataTransfer.setData("text/plain", item.dataset.path);
            ev.dataTransfer.effectAllowed = "copyMove";
        });
        new MutationObserver(() => this.markSidebar()).observe(side, { childList: true, subtree: true });

        // Splitters
        this.splitter(this.el.splitSide, "sidebar_width", +1, [120, 480]);
        this.splitter(this.el.splitPreview, "preview_width", -1, [200, 1600]);

        // Maximized preview: arrows to the neighbours, a click on the backdrop closes.
        this.el.previewNav.addEventListener("click", () => this.maximize(false));
    }

    markSidebar() {
        for (const item of this.el.sidebar.querySelectorAll(".bf-side-item"))
            item.classList.toggle("bf-current", item.dataset.path === this.dir);
    }

    splitter(handle, key, sign, [lo, hi]) {
        handle.addEventListener("pointerdown", ev => {
            ev.preventDefault();
            handle.setPointerCapture(ev.pointerId);
            const start = ev.clientX, width = this.view[key];
            const move = e => {
                this.view[key] = Math.max(lo, Math.min(hi, width + sign * (e.clientX - start)));
                this.applyView();
            };
            const up = () => {
                handle.removeEventListener("pointermove", move);
                handle.removeEventListener("pointerup", up);
                this.send({ type: "view", key, value: this.view[key] });
            };
            handle.addEventListener("pointermove", move);
            handle.addEventListener("pointerup", up);
        });
    }

    // Pressing on an item selects it (so it can be dragged at once); pressing
    // on a selected item without keys waits for the click, so a drag takes the
    // whole selection along. Pressing on the background starts a rubber band.
    onPointerDown(ev) {
        if (ev.button !== 0 || ev.target.closest(".bf-rename")) return;
        this.el.scroller.focus({ preventScroll: true });
        const cell = ev.target.closest(".bf-cell");
        this.pressed = null;
        if (cell) {
            const path = cell.dataset.path;
            if (this.selected.has(path) && !ev.ctrlKey && !ev.shiftKey && !ev.metaKey) this.pressed = path;
            else if (!ev.ctrlKey && !ev.metaKey) this.select(path, { shift: ev.shiftKey });
            return;
        }
        if (ev.offsetX > this.el.scroller.clientWidth) return;     // the scrollbar
        this.startBand(ev);
    }

    onClick(ev) {
        const cell = ev.target.closest(".bf-cell");
        if (!cell) return;
        const path = cell.dataset.path;
        if (ev.ctrlKey || ev.metaKey) this.select(path, { ctrl: true, shift: ev.shiftKey });
        else if (this.pressed === path) this.select(path);
        this.pressed = null;
    }

    startBand(ev) {
        const sc = this.el.scroller, band = this.el.band;
        const box = sc.getBoundingClientRect();
        const at = e => ({ x: e.clientX - box.left, y: e.clientY - box.top + sc.scrollTop });
        const start = at(ev);
        const base = ev.ctrlKey || ev.metaKey ? new Set(this.selected) : new Set();
        if (!base.size) this.clearSelection();
        let moved = false, last = ev;
        sc.setPointerCapture(ev.pointerId);
        const update = () => {
            const now = at(last);
            const x0 = Math.min(start.x, now.x), x1 = Math.max(start.x, now.x);
            const y0 = Math.min(start.y, now.y), y1 = Math.max(start.y, now.y);
            Object.assign(band.style, { left: `${x0}px`, top: `${y0}px`, width: `${x1 - x0}px`, height: `${y1 - y0}px` });
            band.hidden = false;
            const m = this.metrics();
            const r0 = Math.max(0, Math.floor(y0 / m.h)), r1 = Math.min(m.rows - 1, Math.floor(y1 / m.h));
            const c0 = m.grid ? Math.max(0, Math.floor(x0 / m.w)) : 0;
            const c1 = m.grid ? Math.min(m.cols - 1, Math.floor(x1 / m.w)) : 0;
            this.selected = new Set(base);
            for (let r = r0; r <= r1; r++) for (let c = c0; c <= c1; c++) {
                const pos = r * m.cols + c;
                if (pos < this.order.length) this.selected.add(this.pathAt(pos));
            }
            this.render();
        };
        const move = e => {
            last = e;
            if (!moved && Math.hypot(e.clientX - ev.clientX, e.clientY - ev.clientY) < 4) return;
            moved = true;
            // Near the top or bottom edge, scroll along.
            const edge = 24;
            if (e.clientY < box.top + edge) sc.scrollTop -= 20;
            else if (e.clientY > box.bottom - edge) sc.scrollTop += 20;
            update();
        };
        const up = () => {
            sc.removeEventListener("pointermove", move);
            sc.removeEventListener("pointerup", up);
            band.hidden = true;
            this.selectionChanged();
        };
        sc.addEventListener("pointermove", move);
        sc.addEventListener("pointerup", up);
    }

    onKey(ev) {
        const t = ev.target;
        if (t === this.el.pathInput || t === this.el.searchInput || t.classList?.contains("bf-rename")) return;
        if (t.closest?.(".bw-modal-overlay") || t.closest?.(".bf-pv")) return;
        const key = ev.key, ctrl = ev.ctrlKey || ev.metaKey, alt = ev.altKey, shift = ev.shiftKey;
        const m = this.metrics();
        const pos = this.focus === null ? -1 : this.posOf(this.focus);
        const page = Math.max(1, Math.floor(this.el.scroller.clientHeight / m.h) - 1) * m.cols;
        let handled = true;
        if (alt && key === "ArrowLeft") this.act("back");
        else if (alt && key === "ArrowRight") this.act("forward");
        else if (alt && key === "ArrowUp") this.act("up");
        else if (alt && key === "Enter") this.act("properties");
        else if (alt && (key === "p" || key === "P")) this.act("preview");
        else if (alt && (key === "d" || key === "D")) this.focusPath();
        else if (this.maximized && key === "Escape") this.maximize(false);
        else if (this.maximized && (key === "ArrowLeft" || key === "ArrowUp")) this.moveTo(pos - 1, ev);
        else if (this.maximized && (key === "ArrowRight" || key === "ArrowDown")) this.moveTo(pos + 1, ev);
        else if (key === "ArrowDown") this.moveTo(pos + m.cols, ev);
        else if (key === "ArrowUp") this.moveTo(pos < 0 ? 0 : pos - m.cols, ev);
        else if (key === "ArrowRight" && m.grid) this.moveTo(pos + 1, ev);
        else if (key === "ArrowLeft" && m.grid) this.moveTo(pos - 1, ev);
        else if (key === "Home") this.moveTo(0, ev);
        else if (key === "End") this.moveTo(this.order.length - 1, ev);
        else if (key === "PageDown") this.moveTo(pos + page, ev);
        else if (key === "PageUp") this.moveTo(pos - page, ev);
        else if (key === " " && ctrl && this.focus !== null) this.select(this.focus, { ctrl: true });
        else if (key === " " && !this.typingAhead() && this.focus !== null) this.select(this.focus);
        else if (key === "Enter") { const sel = this.selection(); if (sel.length === 1) this.open(sel[0]); }
        else if (key === "Backspace") this.act("back");
        else if (key === "F5") this.act("refresh");
        else if (key === "F2") this.act("rename");
        else if (key === "F3" || (ctrl && (key === "f" || key === "e"))) { this.el.searchInput.focus(); this.el.searchInput.select(); }
        else if (key === "F4" || (ctrl && key === "l")) this.focusPath();
        else if (key === "Delete") this.act(shift ? "delete" : "trash");
        else if (key === "Escape") {
            if (this.search.active) this.leaveSearch(true);
            else this.clearSelection();
        }
        else if ((key === "F10" && shift) || key === "ContextMenu") {
            const cell = this.pool.find(c => !c.hidden && c.dataset.path === this.focus);
            const r = (cell ?? this.el.scroller).getBoundingClientRect();
            this.contextMenu(r.left + 24, r.top + r.height / 2, this.selection());
        }
        else if (ctrl && shift && key >= "1" && key <= "6" || ctrl && shift && /^Digit[1-6]$/.test(ev.code)) {
            const [layout, scale] = VIEW_PRESETS[Number(ev.code.slice(-1)) - 1];
            this.view[layout === "grid" ? "grid_scale" : "list_scale"] = scale;
            this.send({ type: "view", key: layout === "grid" ? "grid_scale" : "list_scale", value: scale });
            this.setView("layout", layout);
        }
        else if (ctrl && shift && (key === "N" || key === "n")) this.act("new_folder");
        else if (ctrl && shift && (key === "C" || key === "c")) this.act("copy_path");
        else if (ctrl && shift && (key === "Z" || key === "z")) this.act("redo");
        else if (ctrl && key === "a") this.selectAll();
        else if (ctrl && key === "c") this.act("copy");
        else if (ctrl && key === "x") this.act("cut");
        else if (ctrl && key === "v") this.act("paste");
        else if (ctrl && key === "z") this.act("undo");
        else if (ctrl && key === "y") this.act("redo");
        else if (ctrl && key === "h") this.act("hidden");
        else if (!ctrl && !alt && key.length === 1) this.typeAhead(key);
        else handled = false;
        if (handled) {
            ev.preventDefault();
            ev.stopPropagation();
        }
    }

    focusPath() {
        this.el.pathInput.focus();
        this.el.pathInput.select();
    }

    // A name being typed: keys within a second of each other add to it.
    typingAhead() { return performance.now() - this.typeahead.time < 1000; }

    // Typing a name's first letters jumps to it.
    typeAhead(key) {
        const now = performance.now();
        const t = this.typeahead;
        const again = this.typingAhead();
        t.text = again ? t.text + key.toLowerCase() : key.toLowerCase();
        t.time = now;
        const start = this.focus === null ? 0 : this.posOf(this.focus) + (again && t.text.length > 1 ? 0 : 1);
        const n = this.order.length;
        for (let k = 0; k < n; k++) {
            const pos = (start + k) % n;
            if (this.entries.names[this.order[pos]].toLowerCase().startsWith(t.text)) {
                this.select(this.pathAt(pos));
                this.scrollTo(this.pathAt(pos));
                return;
            }
        }
    }

    // ── Drag and drop ─────────────────────────────────────────────────────────

    onDragStart(ev) {
        const cell = ev.target.closest(".bf-cell");
        if (!cell) return;
        if (!this.selected.has(cell.dataset.path)) this.select(cell.dataset.path);
        const paths = this.selection();
        this.dragging = { paths };
        this.pressed = null;
        ev.dataTransfer.setData("text/plain", paths.join("\n"));
        ev.dataTransfer.effectAllowed = "copyMove";
    }

    // Where a drop at `ev` goes: a folder under the pointer (not one being
    // dragged), a favorite, the Favorites list (to pin), or this folder.
    dropTarget(ev) {
        const side = ev.target.closest?.(".bf-sidebar");
        if (side) {
            const item = ev.target.closest(".bf-side-item");
            if (this.dragging?.pin) {
                const list = ev.target.closest('.bf-side-list[data-group="favorites"]');
                if (!list) return null;
                const items = [...list.querySelectorAll(".bf-side-item")];
                return { reorder: true, node: item ?? list, to: item ? items.indexOf(item) + 1 : items.length };
            }
            if (item) return { dest: item.dataset.path, node: item };
            if (ev.target.closest('[data-group="favorites"]') && this.dragging)
                return { pin: true, node: side.querySelector('.bf-side-list[data-group="favorites"]') };
            return null;
        }
        const cell = ev.target.closest(".bf-cell");
        if (cell) {
            const i = this.entries.index.get(cell.dataset.path);
            if (this.entries.isFolder(i) && !this.dragging?.paths.includes(cell.dataset.path))
                return { dest: cell.dataset.path, node: cell };
        }
        if (this.search.active || this.dragging?.pin) return null;
        return { dest: this.dir, node: null };
    }

    markDrop(node) {
        if (this.dropNode === node) return;
        this.dropNode?.classList.remove("bf-drop");
        this.dropNode = node;
        node?.classList.add("bf-drop");
    }

    dropEffect(ev, target) {
        if (target.reorder || target.pin) return "link";
        if (!this.dragging) return "copy";
        if (ev.ctrlKey) return "copy";
        if (ev.shiftKey) return "move";
        return "move";
    }

    onDragOver(ev) {
        ev.stopPropagation();
        const files = !this.dragging && ev.dataTransfer.types.includes("Files");
        if (!this.dragging && !files) return;
        const target = this.dropTarget(ev);
        if (!target) { this.markDrop(null); return; }
        ev.preventDefault();
        ev.dataTransfer.dropEffect = this.dropEffect(ev, target) === "link" ? "move" : this.dropEffect(ev, target);
        this.markDrop(target.node);
    }

    onDrop(ev) {
        ev.preventDefault();
        ev.stopPropagation();
        this.markDrop(null);
        const target = this.dropTarget(ev);
        const dragging = this.dragging;
        this.dragging = null;
        if (!target) return;
        if (!dragging) {
            const items = [...ev.dataTransfer.items];
            if (items.some(it => it.webkitGetAsEntry?.()?.isDirectory))
                this.showError("Folders can't be uploaded, only files: drop the files inside it.");
            const files = items.filter(it => it.kind === "file" && !it.webkitGetAsEntry?.()?.isDirectory).map(it => it.getAsFile());
            if (files.length) this.upload(files, target.dest ?? this.dir);
            return;
        }
        if (target.reorder) return this.send({ type: "pin", paths: [dragging.pin], to: target.to });
        if (target.pin) return this.send({ type: "pin", paths: dragging.paths });
        const mode = ev.ctrlKey ? "copy" : ev.shiftKey ? "move" : "auto";
        this.send({ type: "drop", paths: dragging.paths, dest: target.dest, mode });
    }
}

function splitKey(key) {
    const parts = key.split("|");
    const step = parts.pop(), mtime = parts.pop();
    return [parts.join("|"), mtime, step];
}
function versionOf(key) { return key.slice(0, key.lastIndexOf("|")); }

function ago(seconds) {
    if (seconds < 90) return "just now";
    if (seconds < 5400) return `${Math.round(seconds / 60)} minutes ago`;
    if (seconds < 129600) return `${Math.round(seconds / 3600)} hours ago`;
    return `${Math.round(seconds / 86400)} days ago`;
}
