#pragma once
#include "native.hpp"
#ifdef WINSHOT_USE_RUST_CORE
#include <winshot_core.h>
#include "scroll_overlap.hpp"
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

struct WheelPacing {
    int step=1;
    UINT delay=96;
    void Observe(int offset,int viewport,double elapsed) {
        const int travel=std::abs(offset);
        if (!travel || elapsed>180 || travel>viewport*.68) {
            step=std::max(1,step/2);
            delay=std::min(240u,delay+32);
        } else {
            const int safe=std::max(1,viewport*step/(2*travel));
            step=std::min({step+1,8,safe});
            delay=std::max(48u,delay-12);
        }
    }
};

class ScrollSession {
    winshot_scroll_handle* value{};
    Image anchor;
    bool horizontal{};
    bool locked{};
    ScrollOverlap overlap;
    unsigned viewport{};
    unsigned width{};

    void Begin(bool sideways) {
        winshot_scroll_free(std::exchange(value, nullptr));
        horizontal = sideways;
        if (winshot_scroll_begin(CoreImage(anchor), sideways ? WINSHOT_HORIZONTAL : WINSHOT_VERTICAL,
            128u * 1024 * 1024, &value) != WINSHOT_OK) Check(E_FAIL);
    }
public:
    explicit ScrollSession(Image first) : anchor(std::move(first)), viewport(anchor.height), width(anchor.width) { Begin(false); }
    ScrollSession(const ScrollSession&) = delete;
    ScrollSession& operator=(const ScrollSession&) = delete;
    ~ScrollSession() { winshot_scroll_free(value); }
    bool Locked() const { return locked; }
    bool Horizontal() const { return horizontal; }

    int Feed(winshot_bgra frame, ScrollWay way, bool automatic, int32_t& offset) {
        // Keep the original until the first motion. A manual first step
        // may be on the other axis. Never reset a growing canvas.
        if (frame.width!=width || frame.height!=viewport) return WINSHOT_AMBIGUOUS;
        if (!Locked() && Sideways(way)!=horizontal) Begin(Sideways(way));
        // Give Rust unmasked pixels, including the last fifth of the frame.
        // A fixed footer can have real scrolling text and rail controls above it.
        auto result = winshot_scroll_feed(value, frame, &offset);
        if (!automatic && !Locked() && result == WINSHOT_AMBIGUOUS) {
            Begin(!horizontal);
            result = winshot_scroll_feed(value, frame, &offset);
        }
        if (result == WINSHOT_OK) {
            if (!horizontal) {
                if (!locked && offset) overlap.Start(CoreImage(anchor));
                if (locked || offset) overlap.Observe(frame,offset);
            }
            if (offset) {
                locked=true;
                anchor = {};
            }
        }
        return result;
    }
    int Preview(winshot_raster* image) const {
        return winshot_scroll_preview(value, 408, image);
    }
    int Finish(bool partial, winshot_raster* image) {
        const auto finish = partial ? winshot_scroll_finish_partial : winshot_scroll_finish;
        const auto result=finish(std::exchange(value, nullptr), image);
        if (result==WINSHOT_OK && !horizontal) overlap.Repair(*image,viewport);
        return result;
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
