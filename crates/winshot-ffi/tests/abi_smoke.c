#include "winshot_core.h"
#include <string.h>

static int morph_smoke(void) {
    const char *from = "M0 0H2";
    const char *to = "M4 0H6";
    WinshotMorphPlan *plan = winshot_morph_plan_create(from, to, 2);
    if (!plan || winshot_morph_plan_stroke_count(plan) != 1) return 11;

    float xy[4], alpha;
    uint32_t count;
    uint8_t closed;
    int32_t result = winshot_morph_plan_eval(plan, 0.5f, xy, 4, &count, &closed, &alpha, 1);
    winshot_morph_plan_destroy(plan);
    if (result != WINSHOT_OK || xy[0] != 2.0f || xy[2] != 4.0f ||
        count != 2 || closed != 0 || alpha != 1.0f) return 12;

    float position = 0.0f, velocity = 0.0f;
    if (winshot_morph_spring_step(&position, &velocity, 1.0f, 0.016f, 380.0f, 28.0f) != 0
        || position <= 0.0f) return 13;

    WinshotMorphAnimation *animation = winshot_morph_animation_create(from, to, 2, 1);
    if (!animation || winshot_morph_animation_stroke_count(animation) != 1) return 14;
    if (winshot_morph_animation_retarget(animation, from) != WINSHOT_OK
        || winshot_morph_animation_step(animation, 0.0f) != 1) return 15;
    result = winshot_morph_animation_eval(animation, xy, 4, &count, &closed, &alpha, 1);
    winshot_morph_animation_destroy(animation);
    return result == WINSHOT_OK && xy[0] == 0.0f && xy[2] == 2.0f ? 0 : 16;
}

int main(void) {
    if (winshot_core_abi_version() != 1) return 1;

    const winshot_rect local = {-5, 0, 10, 10};
    const winshot_rect display = {0, 0, 100, 100};
    winshot_rect inside;
    if (winshot_geometry_intersect(local, display, &inside) != WINSHOT_OK) return 2;
    if (inside.x != 0 || inside.width != 5 || inside.height != 10) return 3;

    const uint8_t pixels[] = {1, 2, 3, 255, 35, 235, 16, 128};
    const winshot_bgra first = {pixels, sizeof pixels, 2, 1, sizeof pixels};
    winshot_buffer encoded;
    if (winshot_pixels_encode(first, WINSHOT_LOSSLESS_WEBP, &encoded) != WINSHOT_OK) return 4;

    winshot_raster decoded;
    const int32_t status = winshot_pixels_decode(encoded.data, encoded.len, WINSHOT_LOSSLESS_WEBP, &decoded);
    winshot_buffer_free(encoded);
    if (status != WINSHOT_OK) return 5;
    const int matches = decoded.width == 2 && decoded.height == 1 && decoded.stride == sizeof pixels
        && decoded.buffer.len == sizeof pixels && memcmp(decoded.buffer.data, pixels, sizeof pixels) == 0;
    winshot_buffer_free(decoded.buffer);
    if (!matches) return 6;

    const winshot_rect area = {0, 0, 2, 1};
#if defined(_WIN32)
    const uint32_t sampling = WINSHOT_RESAMPLE_WINDOWS_BICUBIC;
#else
    const uint32_t sampling = WINSHOT_RESAMPLE_PORTABLE;
#endif
    if (winshot_pixels_transform_with(first, area, 1, 1, 0, 0, sampling, &decoded) != WINSHOT_OK) return 7;
    const int resized = decoded.width == 1 && decoded.height == 1 && decoded.buffer.len == 4;
    winshot_buffer_free(decoded.buffer);
    if (!resized) return 8;

    if (winshot_pixels_transform_with(first, area, 4, 1, 0, 0, WINSHOT_RESAMPLE_PORTABLE_BICUBIC,
                                      &decoded) != WINSHOT_OK) return 9;
    const int portable = decoded.width == 4 && decoded.height == 1 && decoded.buffer.len == 16;
    winshot_buffer_free(decoded.buffer);
    return portable ? morph_smoke() : 10;
}
