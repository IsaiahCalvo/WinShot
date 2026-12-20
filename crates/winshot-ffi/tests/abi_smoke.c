#include "winshot_core.h"
#include <string.h>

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
    return matches ? 0 : 6;
}

