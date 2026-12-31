#pragma once
#include "native.hpp"
#ifdef WINSHOT_USE_RUST_CORE
#include <winshot_core.h>
#include <utility>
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
// Direction indices match the automatic scroll selector.
enum class ScrollWay { Down, Up, Right, Left };
constexpr bool Sideways(ScrollWay way) { return way == ScrollWay::Right || way == ScrollWay::Left; }
constexpr int ScrollDelta(ScrollWay way, int step) {
    return (way == ScrollWay::Right || way == ScrollWay::Up ? WHEEL_DELTA : -WHEEL_DELTA) * step;
}

class ScrollSession {
    winshot_scroll_handle* value{};
    Image anchor;
    bool horizontal{};

    void Begin(bool sideways) {
        winshot_scroll_free(std::exchange(value, nullptr));
        if (winshot_scroll_begin(CoreImage(anchor), sideways ? WINSHOT_HORIZONTAL : WINSHOT_VERTICAL,
            128u * 1024 * 1024, &value) != WINSHOT_OK) Check(E_FAIL);
        horizontal = sideways;
    }
public:
    explicit ScrollSession(Image first) : anchor(std::move(first)) { Begin(false); }
    ScrollSession(const ScrollSession&) = delete;
    ScrollSession& operator=(const ScrollSession&) = delete;
    ~ScrollSession() { winshot_scroll_free(value); }
    bool Locked() const { return anchor.pixels.empty(); }
    bool Horizontal() const { return horizontal; }

    int Feed(winshot_bgra frame, ScrollWay way, bool automatic, int32_t& offset) {
        // Keep the original until the first motion. A manual first step
        // may be on the other axis. Never reset a growing canvas.
        if (!Locked() && Sideways(way) != horizontal) Begin(Sideways(way));
        auto result = winshot_scroll_feed(value, frame, &offset);
        if (!automatic && !Locked() && result == WINSHOT_AMBIGUOUS) {
            Begin(!horizontal);
            result = winshot_scroll_feed(value, frame, &offset);
        }
        if (result == WINSHOT_OK && offset) anchor = {};
        return result;
    }
    int Finish(bool partial, winshot_raster* image) {
        const auto finish = partial ? winshot_scroll_finish_partial : winshot_scroll_finish;
        return finish(std::exchange(value, nullptr), image);
    }
};

struct CoreBuffer {
    winshot_buffer value{};
    CoreBuffer() = default;
    CoreBuffer(const CoreBuffer&) = delete;
    CoreBuffer& operator=(const CoreBuffer&) = delete;
    ~CoreBuffer() { winshot_buffer_free(value); }
};
#endif
}
