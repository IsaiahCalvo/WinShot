#pragma once
#include "native.hpp"
#include <algorithm>
#include <cstring>
#include <winshot_core.h>

namespace ws {
// Identify a fixed pane only at a strong divider, with repeated structure
// stationary inside it and changed pixels on the document side. Ignore
// toolbar corners where shadows can appear on the first scroll tick.
struct ScrollRail {
    unsigned start{}, size{};
    uint32_t background{};
    bool sideways{};
    static const uint8_t* At(winshot_bgra frame, bool horizontal, unsigned cross, unsigned along) {
        return frame.data + (horizontal ? cross : along) * frame.stride + (horizontal ? along : cross) * 4ull;
    }
    static uint32_t Pixel(const uint8_t* p) {
        uint32_t value;
        std::memcpy(&value, p, 4);
        return value;
    }
    static ScrollRail Detect(winshot_bgra first, winshot_bgra next, bool horizontal, bool farEdge) {
        if (first.width!=next.width || first.height!=next.height) return {};
        const unsigned length=horizontal ? first.width : first.height;
        const unsigned cross=horizontal ? first.height : first.width;
        const unsigned margin=length/5;
        unsigned structured{}, boundary{}, distance{};
        uint32_t color{};
        int votes{};
        for (;distance<cross*60/100;++distance) {
            const auto index=farEdge ? cross-1-distance : distance;
            unsigned border{},edges{},changes{};
            uint32_t prior{};
            for (auto i=margin;i<length-margin;++i) {
                const auto pixel=Pixel(At(first,horizontal,index,i));
                if (pixel!=Pixel(At(next,horizontal,index,i))) ++changes;
                if (pixel!=Pixel(At(first,horizontal,farEdge ? index-1 : index+1,i))) ++border;
                if (i>margin && pixel!=prior) ++edges;
                prior=pixel;
                if (!votes) color=pixel;
                votes+=pixel==color ? 1 : -1;
            }
            if (changes) break;
            if (edges>=4) ++structured;
            if (border>(length-2*margin)/2) boundary=distance+1;
        }
        if (distance==cross*60/100 || boundary<64 || boundary>cross*45/100 ||
            distance-boundary>cross/10 || structured<24) return {};
        return {farEdge ? cross-boundary : 0,boundary,color,horizontal};
    }
    // Match against a flat extension of the panel. Retain the untouched
    // first viewport for the final composite, in document coordinates.
    void Paint(uint8_t* pixels, size_t stride, unsigned length, const Image* original=nullptr) const {
        if (!size) return;
        const unsigned keep=original ? (sideways ? original->width : original->height) : 0;
        for (unsigned i=0;i<length;++i) {
            for (unsigned j=start;j<start+size;++j) {
                const auto x=sideways ? i : j, y=sideways ? j : i;
                const auto source=i<keep ? original->pixels.data()+4ull*(y*original->width+x)
                    : reinterpret_cast<const uint8_t*>(&background);
                std::memcpy(pixels+y*stride+4ull*x,source,4);
            }
        }
    }
};
}
