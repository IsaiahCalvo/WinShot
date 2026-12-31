#ifndef WINSHOT_CORE_H
#define WINSHOT_CORE_H

#include <stddef.h>
#include <stdint.h>

#if defined(_WIN32) && defined(WINSHOT_USE_DLL)
#define WINSHOT_API __declspec(dllimport)
#else
#define WINSHOT_API
#endif

/* MSVC static clients use the Windows SDK import library for native sampling. */
#if defined(_WIN32) && defined(_MSC_VER) && !defined(WINSHOT_USE_DLL)
#pragma comment(lib, "gdiplus.lib")
#endif

#ifdef __cplusplus
extern "C" {
#endif

/* Input spans must be valid, aligned, and readable for the duration of the call.
   Output pointers must be aligned, writable, and disjoint from all other arguments.
   On failure outputs remain untouched. On success the caller owns new buffers or
   handles. Free owned buffers exactly once using the original pointer and length.
   Handle calls must be serialized by the caller. Free functions accept NULL. */
typedef enum winshot_status {
    WINSHOT_OK = 0,
    WINSHOT_INVALID_INPUT = 1,
    WINSHOT_INVALID_DATA = 2,
    WINSHOT_UNSUPPORTED = 3,
    WINSHOT_LIMIT = 4,
    WINSHOT_AMBIGUOUS = 5,
    WINSHOT_NOT_FOUND = 6
} winshot_status;

typedef struct winshot_buffer { uint8_t *data; size_t len; } winshot_buffer;
typedef struct winshot_rect { int32_t x, y, width, height; } winshot_rect;
typedef struct winshot_rect_f64 { double x, y, width, height; } winshot_rect_f64;
typedef struct winshot_rgba { uint8_t r, g, b, a; } winshot_rgba;
typedef struct winshot_bgra {
    const uint8_t *data;
    size_t len;
    uint32_t width, height;
    size_t stride;
} winshot_bgra;
typedef struct winshot_raster {
    uint32_t width, height;
    size_t stride;
    winshot_buffer buffer;
} winshot_raster;

typedef struct winshot_project_handle winshot_project_handle;
typedef struct winshot_scroll_handle winshot_scroll_handle;
typedef struct winshot_morph_plan WinshotMorphPlan;
typedef struct winshot_morph_animation WinshotMorphAnimation;
typedef struct winshot_gif_config {
    uint32_t fps, speed_num, speed_den, ping_pong;
} winshot_gif_config;

typedef struct winshot_canvas {
    uint8_t *data;
    size_t len;
    uint32_t width, height;
    size_t stride;
} winshot_canvas;
typedef int32_t (*winshot_render_annotation)(void *context, const uint8_t *json, size_t len,
                                             winshot_rect viewport, winshot_canvas canvas);

typedef enum winshot_color_operation {
    WINSHOT_RGB_TO_HSL, WINSHOT_HSL_TO_RGB, WINSHOT_RGB_TO_CMYK,
    WINSHOT_CMYK_TO_RGB, WINSHOT_SRGB_TO_P3, WINSHOT_P3_TO_SRGB,
    WINSHOT_LUMINANCE
} winshot_color_operation;

typedef enum winshot_pixel_effect {
    WINSHOT_BOX_BLUR, WINSHOT_GAUSSIAN_BLUR, WINSHOT_PIXELATE,
    WINSHOT_MOSAIC, WINSHOT_OPAQUE_FILL
} winshot_pixel_effect;

typedef enum winshot_image_format { WINSHOT_PNG, WINSHOT_LOSSLESS_WEBP } winshot_image_format;
typedef enum winshot_scroll_axis { WINSHOT_VERTICAL, WINSHOT_HORIZONTAL } winshot_scroll_axis;

WINSHOT_API uint32_t winshot_core_abi_version(void);
/* NUL-terminated static string. Do not free. */
WINSHOT_API const char *winshot_core_abi_version_string(void);
WINSHOT_API void winshot_buffer_free(winshot_buffer value);

/* Morph input is NUL-terminated UTF-8 SVG path data in a shared coordinate space.
   Empty paths are allowed. Use 0 for 24 samples, or 2..256. Each path has at most
   64 strokes and 65536 bytes. Create returns NULL on invalid input or limit errors. */
WINSHOT_API WinshotMorphPlan *winshot_morph_plan_create(const char *from_svg_utf8, const char *to_svg_utf8,
                                                       uint32_t samples_per_stroke);
WINSHOT_API void winshot_morph_plan_destroy(WinshotMorphPlan *plan);
WINSHOT_API uint32_t winshot_morph_plan_stroke_count(const WinshotMorphPlan *plan);
/* out_points_cap counts floats, 2 * samples * stroke count. out_stroke_cap is
   the capacity of each metadata array. Output is sequential x,y per vertex, with
   one count, closed flag (0/1), and alpha per stroke. Closed strokes repeat their
   first point. NULL buffers are allowed for zero strokes. Progress accepts [-4, 5].
   Eval returns WINSHOT_OK or WINSHOT_INVALID_INPUT and allocates no memory. */
WINSHOT_API int32_t winshot_morph_plan_eval(const WinshotMorphPlan *plan, float progress,
                                            float *out_points_xy_f32, size_t out_points_cap,
                                            uint32_t *out_stroke_counts, uint8_t *out_stroke_closed,
                                            float *out_stroke_alphas, size_t out_stroke_cap);
/* Spring step returns 1 when settled, 0 while moving, or -1 on invalid input.
   Use stiffness 380 and damping 28 for the animation defaults. */
WINSHOT_API int32_t winshot_morph_spring_step(float *pos_ptr, float *vel_ptr, float target,
                                               float dt_seconds, float stiffness, float damping);

/* Stateful evaluation uses the same buffers and default spring.
   Pass reduced_motion != 0 to start and retarget at the end state.
   Query stroke count again after retarget. Step uses the spring return values. */
WINSHOT_API WinshotMorphAnimation *winshot_morph_animation_create(const char *from_svg_utf8, const char *to_svg_utf8,
                                                                 uint32_t samples_per_stroke, uint8_t reduced_motion);
WINSHOT_API void winshot_morph_animation_destroy(WinshotMorphAnimation *animation);
WINSHOT_API int32_t winshot_morph_animation_retarget(WinshotMorphAnimation *animation, const char *to_svg_utf8);
WINSHOT_API int32_t winshot_morph_animation_step(WinshotMorphAnimation *animation, float dt_seconds);
WINSHOT_API uint32_t winshot_morph_animation_stroke_count(const WinshotMorphAnimation *animation);
WINSHOT_API int32_t winshot_morph_animation_eval(const WinshotMorphAnimation *animation,
                                                 float *out_points_xy_f32, size_t out_points_cap,
                                                 uint32_t *out_stroke_counts, uint8_t *out_stroke_closed,
                                                 float *out_stroke_alphas, size_t out_stroke_cap);

WINSHOT_API int32_t winshot_geometry_intersect(winshot_rect a, winshot_rect b, winshot_rect *out);
WINSHOT_API int32_t winshot_geometry_recording_aspect(winshot_rect region, winshot_rect bounds,
                                                     uint32_t index, winshot_rect *out);
/* Center the largest rectangle with the requested ratio inside region. */
WINSHOT_API int32_t winshot_geometry_crop_aspect(winshot_rect_f64 region, double ratio, winshot_rect_f64 *out);
/* HEX uses RGB, shorthand RGB, or project ARGB. */
WINSHOT_API int32_t winshot_color_parse(const uint8_t *text, size_t len, winshot_rgba *out);
/* Input and output each span four doubles. RGB, S, L, and CMYK are normalized; H is degrees. */
WINSHOT_API int32_t winshot_color_convert(uint32_t op, const double values[4], double out[4]);

WINSHOT_API int32_t winshot_project_new(winshot_bgra image, winshot_project_handle **out);
WINSHOT_API int32_t winshot_project_load(const uint8_t *data, size_t len, winshot_project_handle **out);
WINSHOT_API void winshot_project_free(winshot_project_handle *project);
WINSHOT_API int32_t winshot_project_save(const winshot_project_handle *project, winshot_buffer *out);
WINSHOT_API int32_t winshot_project_schema(const winshot_project_handle *project, winshot_buffer *out);
WINSHOT_API int32_t winshot_project_set_schema(winshot_project_handle *project, const uint8_t *json, size_t len);
WINSHOT_API int32_t winshot_project_add_image(winshot_project_handle *project, winshot_bgra image, uint32_t *index);
/* Returns a flattened PNG. Unsupported annotations fail the complete export. */
WINSHOT_API int32_t winshot_project_flatten(const winshot_project_handle *project, uint32_t expand, winshot_buffer *out);
/* Return local-space revision-cloud curves as JSON with "strokes" and "fill" lists.
 * Each figure contains cubics with start, first, second, and end [x,y] pairs.
 * data is readable for len bytes; out is writable and owns the returned buffer on success. */
WINSHOT_API int32_t winshot_annotation_cloud_paths(const uint8_t *data, size_t len, uint32_t filled, winshot_buffer *out);

/* Use -1 for source pixels or a zero-based index for an embedded image. */
WINSHOT_API int32_t winshot_project_image(const winshot_project_handle *project, int32_t index, winshot_raster *out);
/* The renderer is called synchronously for unsupported non-redaction annotations.
   The JSON and canvas spans are valid only during the callback. The callback may write
   pixels but must not retain the spans, reenter the project, or unwind across the ABI. */
WINSHOT_API int32_t winshot_project_flatten_with(const winshot_project_handle *project, uint32_t expand,
                                                winshot_render_annotation renderer, void *context, winshot_buffer *out);
/* Crop, optionally resize (both dimensions zero to skip), then rotate and flip.
   Turns are clockwise quarter-turns. Flip bit 0 mirrors X and bit 1 mirrors Y. */
WINSHOT_API int32_t winshot_pixels_transform(winshot_bgra image, winshot_rect area, uint32_t width, uint32_t height,
                                           uint32_t turns, uint32_t flips, winshot_raster *out);

/* Sampling modes for the opt-in resize and mosaic APIs. The Windows modes
   require Windows GDI+ and return WINSHOT_UNSUPPORTED on other platforms.
   Portable bicubic uses Catmull-Rom with antialiasing on reduction and
   premultiplied-alpha filtering. Results are returned as straight BGRA. */
typedef enum winshot_resample {
    WINSHOT_RESAMPLE_PORTABLE = 0,
    WINSHOT_RESAMPLE_WINDOWS_BILINEAR = 1,
    WINSHOT_RESAMPLE_WINDOWS_BICUBIC = 2,
    WINSHOT_RESAMPLE_PORTABLE_BICUBIC = 3
} winshot_resample;

WINSHOT_API int32_t winshot_pixels_transform_with(winshot_bgra image, winshot_rect area, uint32_t width,
                                                 uint32_t height, uint32_t turns, uint32_t flips,
                                                 uint32_t sampling, winshot_raster *out);
WINSHOT_API int32_t winshot_pixels_seeded_mosaic(winshot_bgra image, winshot_rect area, uint32_t cell,
                                               int32_t seed, uint32_t sampling, winshot_raster *out);

/* BGRA8 data is top-down and straight alpha. Parameter is radius, cell size, or packed BGR (blue in bits 16–23). */
WINSHOT_API int32_t winshot_pixels_effect(winshot_bgra image, winshot_rect area, uint32_t effect,
                                         uint32_t parameter, int32_t seed, winshot_raster *out);
/* Apply an effect to the union of canvas-space rectangles in a top-down,
   straight-alpha BGRA image. Rectangles are clipped to the image. A zero count
   accepts NULL and returns an image copy. Free out->buffer with winshot_buffer_free.
   Blur radius is clamped to 1–64 px and pixelate block size to 2–64 px. */
WINSHOT_API int32_t winshot_image_erase_rects(winshot_bgra image, const winshot_rect *rects,
                                            size_t count, winshot_raster *out);
WINSHOT_API int32_t winshot_image_blur_rects(winshot_bgra image, const winshot_rect *rects,
                                           size_t count, uint32_t radius, winshot_raster *out);
WINSHOT_API int32_t winshot_image_pixelate_rects(winshot_bgra image, const winshot_rect *rects,
                                               size_t count, uint32_t block_size, uint64_t seed,
                                               winshot_raster *out);
WINSHOT_API int32_t winshot_pixels_encode(winshot_bgra image, uint32_t format, winshot_buffer *out);
WINSHOT_API int32_t winshot_pixels_decode(const uint8_t *data, size_t len, uint32_t format, winshot_raster *out);

WINSHOT_API int32_t winshot_scroll_begin(winshot_bgra first, uint32_t axis, size_t budget, winshot_scroll_handle **out);
WINSHOT_API int32_t winshot_scroll_feed(winshot_scroll_handle *session, winshot_bgra next, int32_t *offset);
/* Render a downscaled healed live preview without consuming the session.
   Zero selects 408 pixels across. Free out->buffer with winshot_buffer_free. */
WINSHOT_API int32_t winshot_scroll_preview(const winshot_scroll_handle *session, uint32_t max_cross, winshot_raster *out);
/* Rows overwritten at the advancing edge by the last successful feed. */
/* Bit 0: trailing content still loading. Bit 1: stationary side rail. */
WINSHOT_API uint32_t winshot_scroll_review_flags(const winshot_scroll_handle *session);
/* Positive for a retraction at the high edge, negative for the low edge. */
WINSHOT_API int32_t winshot_scroll_retracted_rows(const winshot_scroll_handle *session);
WINSHOT_API size_t winshot_scroll_replaced_rows(const winshot_scroll_handle *session);
/* Consumes the session when session and out are valid pointers.
   An unresolved ambiguous match or size limit returns an error and leaves out untouched. */
WINSHOT_API int32_t winshot_scroll_finish(winshot_scroll_handle *session, winshot_raster *out);
/* Consumes the session and returns only pixels stitched before any rejected feed. */
WINSHOT_API int32_t winshot_scroll_finish_partial(winshot_scroll_handle *session, winshot_raster *out);
WINSHOT_API void winshot_scroll_free(winshot_scroll_handle *session);

/* Text is UTF-8 with a byte length and no terminating NUL. */
WINSHOT_API int32_t winshot_qr_decode(winshot_bgra image, uint32_t deep, winshot_buffer *text, winshot_rect *bounds);
/* Each returned record is a little-endian u32 input index followed by a little-endian u16 delay in centiseconds. */
WINSHOT_API int32_t winshot_gif_timeline(const uint16_t *delays, size_t len, uint32_t first, uint32_t last,
                                        winshot_gif_config options, winshot_buffer *out);

#ifdef __cplusplus
}
#endif

#endif
