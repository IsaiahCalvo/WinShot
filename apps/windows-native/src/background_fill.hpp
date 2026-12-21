#pragma once
#include "native.hpp"
#include <span>

namespace ws {
RECT IntersectPixels(RECT a, RECT b);
Image CropPixels(const Image& source, RECT rect);
void FillBackground(const Image& source, RECT box, std::span<const RECT> masks, Image& tile);
}
