// The C interface of plars_core (core/src/lib.rs).
//
// Strings are NUL-terminated UTF-8. Every `char *` returned must be freed
// with plars_string_free, every bitmap with plars_bitmap_free. A renderer is
// not thread-safe: use it from one serial queue.

#ifndef PLARS_CORE_H
#define PLARS_CORE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct PlarsRenderer PlarsRenderer;

typedef struct PlarsBitmap {
    uint8_t *data;   // premultiplied RGBA, len == width * height * 4
    size_t len;
    uint32_t width;
    uint32_t height;
} PlarsBitmap;

void plars_string_free(char *s);
void plars_bitmap_free(PlarsBitmap b);

PlarsRenderer *plars_renderer_new(void);
void plars_renderer_free(PlarsRenderer *r);

// {"ok":true,"pages":[{"width","height","hash"}],"warnings":[…]} or {"ok":false,"errors":[…]}
char *plars_compile(PlarsRenderer *r, const char *root, const char *main, const char *overlay_json);
PlarsBitmap plars_render(PlarsRenderer *r, size_t page, double pixel_per_pt);
/* One tile of a page: the width x height pixel rectangle at (x, y) at pixel_per_pt. */
PlarsBitmap plars_render_region(PlarsRenderer *r, size_t page, double pixel_per_pt, uint32_t x, uint32_t y, uint32_t width, uint32_t height);
char *plars_page_hash(PlarsRenderer *r, size_t page);
// {"kind":"source","path","line","column"} | {"kind":"url","url"} | {"kind":"spot",…} | {"kind":"none"}
char *plars_click(PlarsRenderer *r, size_t page, double x, double y);
// [{"page","x","y","w","h"}]
char *plars_cursor(PlarsRenderer *r, const char *path, size_t line, size_t column_utf16);

// [{"name","glyph","kind"}]
char *plars_symbols(void);
char *plars_symbol_snippet(const char *text, size_t offset_utf16, const char *name, const char *glyph);

/* Markdown as HTML (free with plars_string_free). */
char *plars_markdown_html(const char *text);

// {"ok":true} | {"ok":false,"error"}
char *plars_init_template(const char *spec, const char *dest);
// {"ok":true,"path"} | {"ok":false,"error"}
char *plars_obtain_package(const char *spec);
// {"cache":path|null,"data":path|null}
char *plars_package_dirs(void);
// "" if valid, else the reason
char *plars_check_spec(const char *spec);
char *plars_typst_version(void);

#ifdef __cplusplus
}
#endif

#endif
