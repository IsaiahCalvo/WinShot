#pragma once
#include "native.hpp"
#ifdef WINSHOT_USE_RUST_CORE
#include <winshot_core.h>
#include "scroll_rail.hpp"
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

class ScrollSession {
    winshot_scroll_handle* value{};
    Image anchor;
    bool horizontal{};
    bool locked{};
    std::array<ScrollRail,2> rails{};
    Image work;
    ScrollOverlap overlap;
    unsigned viewport{};
    unsigned width{};

    bool HasRails() const { return rails[0].size || rails[1].size; }
    winshot_bgra ForMatch(winshot_bgra frame) {
        if (!HasRails() && !overlap.HasFooter()) return frame;
        work.width=frame.width;
        work.height=frame.height;
        work.pixels.resize(4ull*frame.width*frame.height);
        for (unsigned y=0;y<frame.height;++y)
            std::memcpy(work.pixels.data()+4ull*y*frame.width,frame.data+y*frame.stride,4ull*frame.width);
        for (const auto& rail:rails)
            rail.Paint(work.pixels.data(),4ull*frame.width,horizontal ? frame.width : frame.height);
        overlap.Mask(work);
        return CoreImage(work);
    }

    void Begin(bool sideways) {
        winshot_scroll_free(std::exchange(value, nullptr));
        horizontal = sideways;
        if (winshot_scroll_begin(ForMatch(CoreImage(anchor)), sideways ? WINSHOT_HORIZONTAL : WINSHOT_VERTICAL,
            128u * 1024 * 1024, &value) != WINSHOT_OK) Check(E_FAIL);
    }
    void Prepare(winshot_bgra frame, bool sideways) {
        const bool masked=HasRails() || overlap.HasFooter();
        rails={ScrollRail::Detect(CoreImage(anchor),frame,sideways,false),
               ScrollRail::Detect(CoreImage(anchor),frame,sideways,true)};
        if (sideways || HasRails()) overlap={};
        else overlap.FindFooter(CoreImage(anchor),frame);
        if (sideways!=horizontal || masked || HasRails() || overlap.HasFooter()) Begin(sideways);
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
        if (!Locked()) Prepare(frame,Sideways(way));
        if (Locked() && overlap.HasFooter()) {
            // A clock in the header and a late thumbnail in the footer can
            // change together without any scroll. Check the intervening rows.
            bool stationary=true;
            for (unsigned y=viewport/10;y<viewport*2/3 && stationary;++y)
                stationary=!std::memcmp(work.pixels.data()+y*width*4ull,frame.data+y*frame.stride,width*4ull);
            if (stationary) {
                overlap.Refresh(frame);
                offset=0;
                return WINSHOT_OK;
            }
        }
        auto result = winshot_scroll_feed(value, ForMatch(frame), &offset);
        if (!automatic && !Locked() && result == WINSHOT_AMBIGUOUS) {
            Prepare(frame,!horizontal);
            result = winshot_scroll_feed(value, ForMatch(frame), &offset);
        }
        if (result == WINSHOT_OK && offset) {
            if (!locked) overlap.Refresh(CoreImage(anchor));
            if (!horizontal && !HasRails()) overlap.Observe(frame,offset);
            locked=true;
            if (!HasRails()) anchor = {};
        }
        return result;
    }
    int Finish(bool partial, winshot_raster* image) {
        const auto finish = partial ? winshot_scroll_finish_partial : winshot_scroll_finish;
        const auto result=finish(std::exchange(value, nullptr), image);
        if (result==WINSHOT_OK) {
            if (!horizontal && !HasRails()) overlap.Repair(*image,viewport);
            for (const auto& rail:rails)
                rail.Paint(image->buffer.data,image->stride,horizontal ? image->width : image->height,&anchor);
        }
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
