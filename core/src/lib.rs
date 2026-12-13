//! The Typst side of Plars for macOS, behind a small C interface.
//!
//! The Swift app drives one [`Renderer`] from a serial queue: it compiles the
//! document (with the text of unsaved editor buffers laid over the files on
//! disk), rasterizes pages on request, and maps clicks on a page back to the
//! source and the caret forward to the page. It also lists Typst's symbols,
//! works out how to write one at the caret, and fetches packages and
//! templates the way `typst init` does.
//!
//! Strings cross the boundary as NUL-terminated UTF-8; results that carry
//! structure are JSON. Every string or bitmap handed out must be given back
//! to `plars_string_free` / `plars_bitmap_free`.

use std::collections::HashMap;
use std::ffi::{c_char, CStr, CString};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};

pub mod render;
pub mod symbols;
pub mod packages;

pub use render::Renderer;

pub const USER_AGENT: &str = concat!("plars-macos/", env!("CARGO_PKG_VERSION"));

fn arg(p: *const c_char) -> String {
    if p.is_null() {
        return String::new();
    }
    unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned()
}

fn out(s: String) -> *mut c_char {
    CString::new(s.replace('\0', "")).map(CString::into_raw).unwrap_or(std::ptr::null_mut())
}

fn json(v: serde_json::Value) -> *mut c_char {
    out(v.to_string())
}

/// Runs `f`, turning a panic into an error JSON instead of unwinding into Swift.
fn guarded(f: impl FnOnce() -> serde_json::Value) -> *mut c_char {
    match catch_unwind(AssertUnwindSafe(f)) {
        Ok(v) => json(v),
        Err(e) => {
            let msg = e.downcast_ref::<&str>().map(|s| s.to_string())
                .or_else(|| e.downcast_ref::<String>().cloned())
                .unwrap_or_else(|| "internal error".into());
            json(serde_json::json!({ "ok": false, "error": format!("Typst crashed: {msg}"), "errors": [format!("Typst crashed: {msg}")] }))
        }
    }
}

/// Frees a string returned by any `plars_*` function.
#[no_mangle]
pub extern "C" fn plars_string_free(s: *mut c_char) {
    if !s.is_null() {
        unsafe { drop(CString::from_raw(s)) };
    }
}

/// A rendered page: premultiplied RGBA, `width * height * 4` bytes.
#[repr(C)]
pub struct PlarsBitmap {
    pub data: *mut u8,
    pub len: usize,
    pub width: u32,
    pub height: u32,
}

impl PlarsBitmap {
    fn empty() -> PlarsBitmap {
        PlarsBitmap { data: std::ptr::null_mut(), len: 0, width: 0, height: 0 }
    }
}

impl PlarsBitmap {
    /// Hands `rgba` over to C. It travels as a boxed slice, whose allocation
    /// is exactly `len` bytes, so `plars_bitmap_free` frees it with the size
    /// it was allocated with.
    fn new(width: u32, height: u32, rgba: Vec<u8>) -> PlarsBitmap {
        let boxed: Box<[u8]> = rgba.into_boxed_slice();
        let len = boxed.len();
        let data = Box::into_raw(boxed) as *mut u8;
        PlarsBitmap { data, len, width, height }
    }
}

#[no_mangle]
pub extern "C" fn plars_bitmap_free(b: PlarsBitmap) {
    if !b.data.is_null() {
        unsafe { drop(Box::from_raw(std::ptr::slice_from_raw_parts_mut(b.data, b.len))) };
    }
}

/// A new renderer (fonts are scanned here, which takes a moment).
#[no_mangle]
pub extern "C" fn plars_renderer_new() -> *mut Renderer {
    match catch_unwind(Renderer::new) {
        Ok(r) => Box::into_raw(Box::new(r)),
        Err(_) => std::ptr::null_mut(),
    }
}

#[no_mangle]
pub extern "C" fn plars_renderer_free(r: *mut Renderer) {
    if !r.is_null() {
        unsafe { drop(Box::from_raw(r)) };
    }
}

/// Compiles `main` within `root`. `overlay_json` maps absolute paths to the
/// text of open buffers. Returns `{"ok":true,"pages":[{"width","height","hash"}]}`
/// or `{"ok":false,"errors":["file.typ:3: message", …]}`.
#[no_mangle]
pub extern "C" fn plars_compile(r: *mut Renderer, root: *const c_char, main: *const c_char, overlay_json: *const c_char) -> *mut c_char {
    let Some(r) = (unsafe { r.as_mut() }) else { return std::ptr::null_mut() };
    let (root, main, overlay) = (PathBuf::from(arg(root)), PathBuf::from(arg(main)), arg(overlay_json));
    guarded(move || {
        let overlay: HashMap<PathBuf, String> = serde_json::from_str::<HashMap<String, String>>(&overlay)
            .unwrap_or_default()
            .into_iter()
            .map(|(k, v)| (PathBuf::from(k), v))
            .collect();
        r.compile(root, &main, overlay)
    })
}

/// Rasterizes page `page` (0-based) of the last good document.
#[no_mangle]
pub extern "C" fn plars_render(r: *mut Renderer, page: usize, pixel_per_pt: f64) -> PlarsBitmap {
    let Some(r) = (unsafe { r.as_ref() }) else { return PlarsBitmap::empty() };
    match catch_unwind(AssertUnwindSafe(|| r.render(page, pixel_per_pt))) {
        Ok(Some((width, height, rgba))) => PlarsBitmap::new(width, height, rgba),
        _ => PlarsBitmap::empty(),
    }
}

/// Rasterizes the `width`×`height` pixel rectangle at (`x`, `y`) of page
/// `page` at `pixel_per_pt`: one tile of a page too big to render whole.
#[no_mangle]
pub extern "C" fn plars_render_region(r: *mut Renderer, page: usize, pixel_per_pt: f64, x: u32, y: u32, width: u32, height: u32) -> PlarsBitmap {
    let Some(r) = (unsafe { r.as_ref() }) else { return PlarsBitmap::empty() };
    match catch_unwind(AssertUnwindSafe(|| r.render_region(page, pixel_per_pt, x, y, width, height))) {
        Ok(Some((width, height, rgba))) => PlarsBitmap::new(width, height, rgba),
        _ => PlarsBitmap::empty(),
    }
}

/// The hash of page `page` as rendered by `plars_render`, or "" if none.
#[no_mangle]
pub extern "C" fn plars_page_hash(r: *mut Renderer, page: usize) -> *mut c_char {
    let Some(r) = (unsafe { r.as_ref() }) else { return out(String::new()) };
    out(catch_unwind(AssertUnwindSafe(|| r.page_hash(page))).ok().flatten().unwrap_or_default())
}

/// Where a click at (`x`, `y`) pt on `page` leads: `{"kind":"source","path","line","column"}`
/// (line 0-based, column in UTF-16 units), `{"kind":"url","url"}`,
/// `{"kind":"spot","page","x","y","w","h"}` or `{"kind":"none"}`.
#[no_mangle]
pub extern "C" fn plars_click(r: *mut Renderer, page: usize, x: f64, y: f64) -> *mut c_char {
    let Some(r) = (unsafe { r.as_ref() }) else { return std::ptr::null_mut() };
    guarded(|| r.click(page, x, y))
}

/// Where the caret at (`line`, `column` in UTF-16 units) of `path` shows up:
/// `[{"page","x","y","w","h"}, …]` in pt.
#[no_mangle]
pub extern "C" fn plars_cursor(r: *mut Renderer, path: *const c_char, line: usize, column: usize) -> *mut c_char {
    let Some(r) = (unsafe { r.as_ref() }) else { return std::ptr::null_mut() };
    let path = PathBuf::from(arg(path));
    guarded(move || r.cursor(&path, line, column))
}

/// Every symbol of `sym` and `emoji`: `[{"name","glyph","kind"}, …]`.
#[no_mangle]
pub extern "C" fn plars_symbols() -> *mut c_char {
    guarded(|| serde_json::to_value(symbols::all_symbols()).unwrap_or_default())
}

/// How to write symbol `name` at UTF-16 offset `offset` of Typst source `text`.
#[no_mangle]
pub extern "C" fn plars_symbol_snippet(text: *const c_char, offset: usize, name: *const c_char, glyph: *const c_char) -> *mut c_char {
    let (text, name, glyph) = (arg(text), arg(name), arg(glyph));
    let r = catch_unwind(|| {
        let byte = utf16_to_byte(&text, offset);
        symbols::snippet(&text, byte, &name, &glyph)
    });
    out(r.unwrap_or_else(|_| glyph.clone()))
}

/// Markdown (a package README) as HTML: tables, strikethrough, task lists
/// and footnotes as GitHub writes them.
#[no_mangle]
pub extern "C" fn plars_markdown_html(text: *const c_char) -> *mut c_char {
    let text = arg(text);
    let r = catch_unwind(|| {
        use pulldown_cmark::{html, Options, Parser};
        let opts = Options::ENABLE_TABLES | Options::ENABLE_STRIKETHROUGH | Options::ENABLE_TASKLISTS | Options::ENABLE_FOOTNOTES;
        let mut out_html = String::new();
        html::push_html(&mut out_html, Parser::new_ext(&text, opts));
        out_html
    });
    out(r.unwrap_or_default())
}

/// Fetches template package `spec` (`@preview/name[:version]`) and copies its
/// template folder to `dest`: `{"ok":true}` or `{"ok":false,"error"}`.
#[no_mangle]
pub extern "C" fn plars_init_template(spec: *const c_char, dest: *const c_char) -> *mut c_char {
    let (spec, dest) = (arg(spec), PathBuf::from(arg(dest)));
    guarded(move || match packages::init_template(&spec, &dest) {
        Ok(()) => serde_json::json!({ "ok": true }),
        Err(e) => serde_json::json!({ "ok": false, "error": e }),
    })
}

/// Downloads package `spec` into Typst's package cache (or finds it):
/// `{"ok":true,"path"}` or `{"ok":false,"error"}`.
#[no_mangle]
pub extern "C" fn plars_obtain_package(spec: *const c_char) -> *mut c_char {
    let spec = arg(spec);
    guarded(move || match packages::obtain(&spec) {
        Ok(p) => serde_json::json!({ "ok": true, "path": p.display().to_string() }),
        Err(e) => serde_json::json!({ "ok": false, "error": e }),
    })
}

/// Typst's package folders: `{"cache": path|null, "data": path|null}`.
#[no_mangle]
pub extern "C" fn plars_package_dirs() -> *mut c_char {
    guarded(|| {
        let (cache, data) = packages::dirs();
        serde_json::json!({
            "cache": cache.map(|p| p.display().to_string()),
            "data": data.map(|p| p.display().to_string()),
        })
    })
}

/// Checks a package spec: "" if it parses, else the reason it doesn't.
#[no_mangle]
pub extern "C" fn plars_check_spec(spec: *const c_char) -> *mut c_char {
    let spec = arg(spec);
    out(match spec.parse::<typst::syntax::package::PackageSpec>() {
        Ok(_) => String::new(),
        Err(e) => e.to_string(),
    })
}

/// The Typst version this was built with.
#[no_mangle]
pub extern "C" fn plars_typst_version() -> *mut c_char {
    out(TYPST_VERSION.into())
}

/// The version of the `typst` crate in Cargo.lock (see build.rs).
pub const TYPST_VERSION: &str = env!("PLARS_TYPST_VERSION");

/// Byte offset of UTF-16 offset `units` in `text` (clamped, on a char boundary).
pub fn utf16_to_byte(text: &str, units: usize) -> usize {
    let mut n = 0;
    for (i, c) in text.char_indices() {
        if n >= units {
            return i;
        }
        n += c.len_utf16();
    }
    text.len()
}

/// UTF-16 length of `text`.
pub fn utf16_len(text: &str) -> usize {
    text.chars().map(char::len_utf16).sum()
}

pub(crate) fn rel(root: &Path, path: &Path) -> String {
    path.strip_prefix(root).unwrap_or(path).display().to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn typst_version_comes_from_the_lockfile() {
        assert!(TYPST_VERSION.starts_with("0."), "{TYPST_VERSION}");
        let lock = std::fs::read_to_string(concat!(env!("CARGO_MANIFEST_DIR"), "/Cargo.lock")).unwrap();
        assert!(lock.contains(&format!("name = \"typst\"\nversion = \"{TYPST_VERSION}\"")));
    }

    #[test]
    fn bitmaps_round_trip() {
        // spare capacity must not matter: the buffer is freed with the size it had
        let mut v = Vec::with_capacity(4096);
        v.extend_from_slice(&[1u8; 400]);
        let b = PlarsBitmap::new(10, 10, v);
        assert_eq!(b.len, 400);
        assert_eq!(unsafe { *b.data.add(399) }, 1);
        plars_bitmap_free(b);
        plars_bitmap_free(PlarsBitmap::empty());
    }
}
