#pragma once
#include "native.hpp"
#include <algorithm>
#include <cstring>
#include <winshot_core.h>

namespace ws {
// A floating button above a fixed footer can be burned into several joins.
// Keep only the central rows crossing each new seam. They show that same
// content clear of both edge overlays. Never change the core's geometry.
class ScrollOverlap {
    struct Strip {
        int64_t top{};
        unsigned rows{};
        std::vector<uint8_t> pixels;
    };
    std::vector<Strip> strips;
    Strip tail, fixedBottom, endpoint;
    int64_t position{}, low{}, high{};
    size_t used{};
    static constexpr size_t budget=16ull*1024*1024;

    Strip Read(winshot_bgra frame, unsigned y, unsigned rows, bool persistent=false) const {
        const auto bytes=4ull*frame.width;
        if (rows<24 || rows*bytes>budget-(persistent ? used : 0)) return {};
        Strip strip{position+y,rows,std::vector<uint8_t>(rows*bytes)};
        for (unsigned i=0;i<rows;++i)
            std::memcpy(strip.pixels.data()+i*bytes,frame.data+(y+i)*frame.stride,bytes);
        return strip;
    }
public:
    // A floating control can disappear just as the final partial wheel
    // step lands. If the bottom bar has a stationary full-width divider,
    // keep that end of the viewport constant for matching and restore it
    // from the furthest real frame. Never infer a bar from a blank margin.
    void FindFooter(winshot_bgra first, winshot_bgra next) {
        fixedBottom={};
        if (first.width!=next.width || first.height!=next.height || first.height<240) return;
        const auto w=first.width, h=first.height;
        const auto start=h*4/5;
        for (unsigned y=h-1;y>start;--y) {
            const auto a=first.data+y*first.stride, b=next.data+y*next.stride;
            unsigned changed{},border{};
            for (unsigned x=0;x<w;++x) {
                const auto p=a+4ull*x;
                if (std::memcmp(p,b+4ull*x,4)) ++changed;
                if (std::memcmp(p,p-first.stride,4)) ++border;
            }
            if (changed>w/20) break;
            if (border>w*3/4 && h-y>=h/16) {
                if ((h-h*2/3)*4ull*w<=budget) fixedBottom=Read(first,start,h-start);
                break;
            }
        }
    }
    bool HasFooter() const { return fixedBottom.rows!=0; }
    void Mask(Image& work) const {
        if (HasFooter()) std::memcpy(work.pixels.data()+work.pixels.size()-fixedBottom.pixels.size(),
            fixedBottom.pixels.data(),fixedBottom.pixels.size());
    }
    void Refresh(winshot_bgra frame) {
        if (HasFooter() && position==high) {
            // The true endpoint also includes any image that replaced a
            // placeholder while waiting for the page to settle.
            const auto start=frame.height*2/3;
            endpoint=Read(frame,start,frame.height-start);
        }
    }
    void Observe(winshot_bgra frame, int32_t offset) {
        position+=offset;
        low=std::min(low,position);
        if (position<=high) {
            Refresh(frame);
            return;
        }
        // The leading third can contain a sticky toolbar. Leave a gap for
        // large jumps rather than sourcing replacement rows from there.
        const auto center=frame.height/2;
        const auto count=static_cast<unsigned>(std::min<int64_t>(position-high,center-frame.height/3));
        high=position;
        auto strip=Read(frame,center-count,count,true);
        if (strip.rows) {
            used+=strip.pixels.size();
            strips.push_back(std::move(strip));
        }
        tail=Read(frame,center,frame.height*4/5-center);
        Refresh(frame);
    }
    void Repair(winshot_raster& output, unsigned viewport) const {
        if (high-low+viewport!=output.height) return;
        const auto bytes=4ull*output.width;
        const auto apply=[&](const Strip& strip) {
            if (!strip.rows || strip.top<low || strip.top-low+strip.rows>output.height ||
                strip.pixels.size()!=bytes*strip.rows) return;
            auto dest=output.buffer.data+(strip.top-low)*output.stride;
            size_t changed{};
            for (unsigned i=0;i<strip.rows;++i) {
                const auto row=strip.pixels.data()+bytes*i;
                const auto other=dest+i*output.stride;
                if (!std::memcmp(row,other,bytes)) continue;
                for (unsigned x=0;x<output.width;++x)
                    if (std::memcmp(row+4ull*x,other+4ull*x,4)) ++changed;
            }
            // A broadly different strip is an uncertain position, not a
            // local overlay. Keep the original in that case.
            if (!changed || changed*10>size_t(strip.rows)*output.width) return;
            for (unsigned i=0;i<strip.rows;++i)
                std::memcpy(dest+i*output.stride,strip.pixels.data()+bytes*i,bytes);
        };
        for (const auto& strip:strips) apply(strip);
        apply(tail);
        if (endpoint.rows && endpoint.pixels.size()==bytes*endpoint.rows && endpoint.rows<=output.height)
            for (unsigned i=0;i<endpoint.rows;++i)
                std::memcpy(output.buffer.data+(output.height-endpoint.rows+i)*output.stride,
                    endpoint.pixels.data()+bytes*i,bytes);
    }
};
}
