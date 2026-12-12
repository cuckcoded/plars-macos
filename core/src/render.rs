//! The built-in preview backend: the Typst compiler runs in-process and
//! `typst-render` rasterizes pages on request.
//!
//! Unlike tinymist's preview this needs neither tinymist nor a web view. The
//! editor hands over the text of its open buffers with every compile, so
//! unsaved edits show up just as they do in tinymist's preview.
//!
//! The Swift side calls these from one serial queue and coalesces requests
//! (only the newest compile matters; renders at an outdated zoom are dropped).

use std::collections::HashMap;
use std::num::NonZeroUsize;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use serde_json::{json, Value};
use typst::diag::{FileResult, Severity, SourceDiagnostic};
use typst::foundations::{Bytes, Datetime, Duration};
use typst::introspection::PagedPosition;
use typst::layout::{Abs, Frame, FrameItem, Point, Transform};
use typst::syntax::{FileId, RootedPath, Source, VirtualPath, VirtualRoot};
use typst::text::{Font, FontBook};
use typst::utils::{hash128, LazyHash, Scalar};
use typst::{Library, LibraryExt, World, WorldExt};
use typst_ide::{IdeWorld, Jump};
use typst_kit::datetime::Time;
use typst_kit::downloader::SystemDownloader;
use typst_kit::files::{FileLoader, FileStore, FsRoot, SystemFiles};
use typst_kit::fonts::FontStore;
use typst_kit::packages::SystemPackages;
use typst_layout::PagedDocument;

use crate::{rel, utf16_len, utf16_to_byte, USER_AGENT};

pub struct Renderer {
    world: Option<PlarsWorld>,
    fonts: Arc<FontStore>,
    library: Arc<LazyHash<Library>>,
    doc: Option<PagedDocument>,
}

fn spot(page: usize, x: f64, y: f64, w: f64, h: f64) -> Value {
    json!({ "page": page, "x": x, "y": y, "w": w, "h": h })
}

impl Renderer {
    pub fn new() -> Renderer {
        let mut fonts = FontStore::new();
        fonts.extend(typst_kit::fonts::system());
        fonts.extend(typst_kit::fonts::embedded());
        Renderer {
            world: None,
            fonts: Arc::new(fonts),
            library: Arc::new(LazyHash::new(Library::builder().build())),
            doc: None,
        }
    }

    pub fn compile(&mut self, root: PathBuf, main: &Path, overlay: HashMap<PathBuf, String>) -> Value {
        let Some(main_id) = file_id(&root, main) else {
            return json!({ "ok": false, "errors": [format!("{} is outside the project folder", main.display())] });
        };
        match &mut self.world {
            Some(w) if w.root == root => {
                w.main = main_id;
                w.files.loader_mut().overlay = overlay;
                w.files.reset();
                w.time.reset();
            }
            _ => {
                self.world = Some(PlarsWorld::new(root, main_id, overlay, self.fonts.clone(), self.library.clone()));
                self.doc = None;
            }
        }
        let world = self.world.as_ref().unwrap();
        let result = typst::compile::<PagedDocument>(world);
        // drop memoized results unused for 10 compiles, as `typst watch` does; else memory grows with every edit
        typst::comemo::evict(10);
        let warnings: Vec<String> = result.warnings.iter().map(|d| world.describe(d)).collect();
        match result.output {
            Ok(doc) => {
                let pages: Vec<Value> = doc.pages().iter()
                    .map(|p| json!({
                        "width": p.frame.width().to_pt(),
                        "height": p.frame.height().to_pt(),
                        "hash": format!("{:032x}", hash128(p)),
                    }))
                    .collect();
                self.doc = Some(doc);
                json!({ "ok": true, "pages": pages, "warnings": warnings })
            }
            Err(errors) => json!({
                "ok": false,
                "errors": errors.iter().filter(|d| d.severity == Severity::Error).map(|d| world.describe(d)).collect::<Vec<_>>(),
                "warnings": warnings,
            }),
        }
    }

    pub fn page_hash(&self, page: usize) -> Option<String> {
        let p = self.doc.as_ref()?.pages().get(page)?;
        Some(format!("{:032x}", hash128(p)))
    }

    /// Premultiplied RGBA of `page` at `pixel_per_pt`.
    pub fn render(&self, page: usize, pixel_per_pt: f64) -> Option<(u32, u32, Vec<u8>)> {
        let p = self.doc.as_ref()?.pages().get(page)?;
        let pixmap = typst_render::render(p, &typst_render::RenderOptions {
            pixel_per_pt: Scalar::new(pixel_per_pt.clamp(0.05, 32.0)),
            render_bleed: false,
        });
        let (width, height) = (pixmap.width(), pixmap.height());
        Some((width, height, pixmap.take()))
    }

    pub fn click(&self, page: usize, x: f64, y: f64) -> Value {
        self.try_click(page, x, y).unwrap_or_else(|| json!({ "kind": "none" }))
    }

    fn try_click(&self, page: usize, x: f64, y: f64) -> Option<Value> {
        let (world, doc) = (self.world.as_ref()?, self.doc.as_ref()?);
        let pos = PagedPosition { page: NonZeroUsize::new(page + 1)?, point: Point::new(Abs::pt(x), Abs::pt(y)) };
        Some(match typst_ide::jump_from_click(world, doc, &pos)? {
            Jump::File(id, offset) => {
                let path = world.files.loader().system.resolve(id).ok()?;
                let source = world.source(id).ok()?;
                let line = source.lines().byte_to_line(offset)?;
                let start = source.lines().line_to_byte(line)?;
                let column = utf16_len(&source.text()[start..offset]);
                json!({ "kind": "source", "path": path.display().to_string(), "line": line, "column": column })
            }
            Jump::Url(url) => json!({ "kind": "url", "url": url.to_string() }),
            Jump::Position(p) => {
                let mut v = spot(p.page.get() - 1, p.point.x.to_pt(), p.point.y.to_pt(), 0.0, 0.0);
                v["kind"] = json!("spot");
                v
            }
        })
    }

    pub fn cursor(&self, path: &Path, line: usize, column: usize) -> Value {
        Value::Array(self.try_cursor(path, line, column).unwrap_or_default())
    }

    fn try_cursor(&self, path: &Path, line: usize, column: usize) -> Option<Vec<Value>> {
        let (world, doc) = (self.world.as_ref()?, self.doc.as_ref()?);
        let source = world.source(file_id(&world.root, path)?).ok()?;
        let start = source.lines().line_to_byte(line)?;
        let end = source.lines().line_to_range(line).map_or(source.text().len(), |r| r.end);
        let offset = start + utf16_to_byte(&source.text()[start..end], column);
        let spots = typst_ide::jump_from_cursor(doc, &source, offset).into_iter()
            .filter(|pos| pos.page.get() <= doc.pages().len())
            .map(|pos| {
                let page = pos.page.get() - 1;
                text_box(&doc.pages()[page].frame, pos.point).map_or(
                    spot(page, pos.point.x.to_pt(), pos.point.y.to_pt() - 10.0, 2.0, 12.0),
                    |(x, y, w, h)| spot(page, x, y, w, h),
                )
            })
            .collect();
        Some(spots)
    }
}

impl Default for Renderer {
    fn default() -> Self {
        Renderer::new()
    }
}

/// The bounds of the text run that `point` (as returned by
/// `jump_from_cursor`, i.e. on a glyph's baseline) belongs to.
fn text_box(frame: &Frame, point: Point) -> Option<(f64, f64, f64, f64)> {
    fn walk(frame: &Frame, ts: Transform, point: Point) -> Option<(f64, f64, f64, f64)> {
        for (pos, item) in frame.items() {
            match item {
                FrameItem::Group(g) => {
                    let ts = ts.pre_concat(Transform::translate(pos.x, pos.y)).pre_concat(g.transform);
                    if let Some(r) = walk(&g.frame, ts, point) {
                        return Some(r);
                    }
                }
                FrameItem::Text(t) => {
                    let origin = pos.transform(ts);
                    let (w, size) = (t.width().to_pt(), t.size.to_pt());
                    let (x, y) = (origin.x.to_pt(), origin.y.to_pt());
                    let (px, py) = (point.x.to_pt(), point.y.to_pt());
                    if (py - y).abs() < 0.5 && px >= x - 0.5 && px <= x + w + 0.5 {
                        return Some((x, y - size * 0.8, w, size));
                    }
                }
                _ => {}
            }
        }
        None
    }
    walk(frame, Transform::identity(), point)
}

fn file_id(root: &Path, path: &Path) -> Option<FileId> {
    let vpath = VirtualPath::virtualize(root, path).ok()?;
    Some(RootedPath::new(VirtualRoot::Project, vpath).intern())
}

/// Files come from disk and packages from the usual Typst package
/// directories, except that open editor buffers override their files.
struct Loader {
    system: SystemFiles,
    overlay: HashMap<PathBuf, String>,
}

impl FileLoader for Loader {
    fn load(&self, id: FileId) -> FileResult<Bytes> {
        if id.root() == &VirtualRoot::Project {
            if let Some(text) = self.system.resolve(id).ok().and_then(|p| self.overlay.get(&p)) {
                return Ok(Bytes::from_string(text.clone()));
            }
        }
        self.system.load(id)
    }
}

struct PlarsWorld {
    root: PathBuf,
    main: FileId,
    library: Arc<LazyHash<Library>>,
    fonts: Arc<FontStore>,
    files: FileStore<Loader>,
    time: Time,
}

impl PlarsWorld {
    fn new(root: PathBuf, main: FileId, overlay: HashMap<PathBuf, String>, fonts: Arc<FontStore>,
           library: Arc<LazyHash<Library>>) -> PlarsWorld {
        let packages = SystemPackages::new(SystemDownloader::new(USER_AGENT));
        let system = SystemFiles::new(FsRoot::new(root.clone()), packages);
        PlarsWorld {
            root,
            main,
            library,
            fonts,
            files: FileStore::new(Loader { system, overlay }),
            time: Time::system(),
        }
    }

    /// "file.typ:3: message" for the preview's error bar.
    fn describe(&self, d: &SourceDiagnostic) -> String {
        let place = d.span.id().and_then(|id| {
            let line = self.range(d.span).and_then(|r| self.source(id).ok()?.lines().byte_to_line(r.start))?;
            let path = self.files.loader().system.resolve(id).ok()?;
            Some(format!("{}:{}: ", rel(&self.root, &path), line + 1))
        });
        format!("{}{}", place.unwrap_or_default(), d.message)
    }
}

impl World for PlarsWorld {
    fn library(&self) -> &LazyHash<Library> {
        &self.library
    }

    fn book(&self) -> &LazyHash<FontBook> {
        self.fonts.book()
    }

    fn main(&self) -> FileId {
        self.main
    }

    fn source(&self, id: FileId) -> FileResult<Source> {
        self.files.source(id)
    }

    fn file(&self, id: FileId) -> FileResult<Bytes> {
        self.files.file(id)
    }

    fn font(&self, index: usize) -> Option<Font> {
        self.fonts.font(index)
    }

    fn today(&self, offset: Option<Duration>) -> Option<Datetime> {
        self.time.today(offset)
    }
}

impl IdeWorld for PlarsWorld {
    fn upcast(&self) -> &dyn World {
        self
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn project(name: &str, files: &[(&str, &str)]) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("plars-core-test-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        for (f, text) in files {
            std::fs::write(dir.join(f), text).unwrap();
        }
        dir.canonicalize().unwrap()
    }

    #[test]
    fn compiles_renders_and_jumps() {
        let dir = project("ok", &[("main.typ", "#set page(width: 200pt, height: 100pt)\nHello *world*\n#pagebreak()\nTwo")]);
        let mut r = Renderer::new();
        let res = r.compile(dir.clone(), &dir.join("main.typ"), HashMap::new());
        assert_eq!(res["ok"], json!(true), "{res}");
        let pages = res["pages"].as_array().unwrap();
        assert_eq!(pages.len(), 2);
        assert_eq!(pages[0]["width"].as_f64().unwrap().round(), 200.0);
        let (w, h, rgba) = r.render(0, 2.0).unwrap();
        assert_eq!((w, h), (400, 200));
        assert_eq!(rgba.len(), 400 * 200 * 4);
        assert!(rgba.chunks(4).any(|p| p[0] < 128), "some dark text pixels");

        // the caret in "Hello" shows up on page 1
        let spots = r.cursor(&dir.join("main.typ"), 1, 2);
        let spots = spots.as_array().unwrap();
        assert!(!spots.is_empty());
        assert_eq!(spots[0]["page"], json!(0));
        // and clicking there leads back to line 1
        let (x, y) = (spots[0]["x"].as_f64().unwrap() + 3.0, spots[0]["y"].as_f64().unwrap() + 5.0);
        let jump = r.click(0, x, y);
        assert_eq!(jump["kind"], json!("source"), "{jump}");
        assert_eq!(jump["line"], json!(1));
    }

    #[test]
    fn overlay_wins_and_errors_are_described() {
        let dir = project("err", &[("main.typ", "fine")]);
        let mut r = Renderer::new();
        let mut overlay = HashMap::new();
        overlay.insert(dir.join("main.typ"), "#let x = \n#nope()".to_string());
        let res = r.compile(dir.clone(), &dir.join("main.typ"), overlay);
        assert_eq!(res["ok"], json!(false));
        let first = res["errors"][0].as_str().unwrap();
        assert!(first.starts_with("main.typ:"), "{first}");
        let res = r.compile(dir.clone(), &dir.join("main.typ"), HashMap::new());
        assert_eq!(res["ok"], json!(true));
    }

    #[test]
    fn outside_root_is_an_error() {
        let dir = project("outside", &[("main.typ", "x")]);
        let mut r = Renderer::new();
        let res = r.compile(dir.join("sub"), &dir.join("main.typ"), HashMap::new());
        assert_eq!(res["ok"], json!(false));
    }
}
