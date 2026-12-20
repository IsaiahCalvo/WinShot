#pragma once
#include "native.hpp"
#ifdef WINSHOT_USE_RUST_CORE
#include <winshot_core.h>
#endif

namespace ws {
inline unsigned CoreVersion() {
#ifdef WINSHOT_USE_RUST_CORE
    return winshot_core_abi_version();
#else
    return 0;
#endif
}
#ifdef WINSHOT_USE_RUST_CORE
inline winshot_bgra CoreImage(const Image& image) {
    return {image.pixels.data(), image.pixels.size(), image.width, image.height, image.width * 4ull};
}
struct CoreBuffer {
    winshot_buffer value{};
    CoreBuffer() = default;
    CoreBuffer(const CoreBuffer&) = delete;
    CoreBuffer& operator=(const CoreBuffer&) = delete;
    ~CoreBuffer() { winshot_buffer_free(value); }
};
#endif
}
