#pragma once
#include "native.hpp"
#include <algorithm>
#include <cstring>
#include <winshot_core.h>

namespace ws {
// The Windows poller may capture a delayed image after the last wheel tick.
// Retain just the trailing third at the furthest position. Only apply the
// local repaint where the original pixels survived Rust foreground repair.
class ScrollOverlap {
    int64_t position{}, low{}, high{};
    std::vector<uint8_t> original, refreshed;
    static void Read(winshot_bgra frame, std::vector<uint8_t>& dest) {
        const auto bytes=4ull*frame.width;
        const auto start=frame.height*2/3;
        const auto rows=frame.height-start;
        if (bytes*rows>16ull*1024*1024) return;
        dest.resize(bytes*rows);
        for (unsigned i=0;i<rows;++i)
            std::memcpy(dest.data()+bytes*i,frame.data+(start+i)*frame.stride,bytes);
    }
public:
    void Start(winshot_bgra frame) { Read(frame,original); }
    void Observe(winshot_bgra frame, int32_t offset) {
        position+=offset;
        low=std::min(low,position);
        if (position>high) {
            high=position;
            Read(frame,original);
            refreshed.clear();
        } else if (!offset && position==high && !original.empty()) {
            Read(frame,refreshed);
        }
    }
    void Repair(winshot_raster& output, unsigned viewport) const {
        if (refreshed.empty() || original.size()!=refreshed.size() ||
            high-low+viewport!=output.height || refreshed.size()>output.buffer.len) return;
        auto dest=output.buffer.data+output.buffer.len-refreshed.size();
        for (size_t i=0;i<refreshed.size();i+=4) {
            if (std::memcmp(original.data()+i,refreshed.data()+i,4) &&
                !std::memcmp(original.data()+i,dest+i,4))
                std::memcpy(dest+i,refreshed.data()+i,4);
        }
    }
};
}
