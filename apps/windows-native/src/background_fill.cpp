#include "background_fill.hpp"
#include <algorithm>
#include <cmath>
#include <optional>
#include <limits>

namespace ws {
RECT IntersectPixels(RECT a, RECT b) {
    RECT result{};
    IntersectRect(&result, &a, &b);
    return result;
}

Image CropPixels(const Image& source, RECT rect) {
    Image crop{UINT(Width(rect)), UINT(Height(rect)), std::vector<BYTE>(size_t(Width(rect)) * Height(rect) * 4)};
    for (UINT y = 0; y < crop.height; ++y)
        std::copy_n(source.pixels.data() + (size_t(rect.top + y) * source.width + rect.left) * 4,
            size_t(crop.width) * 4, crop.pixels.data() + size_t(y) * crop.width * 4);
    return crop;
}

namespace {
struct Rgb {
    double b{}, g{}, r{};
    Rgb operator+(Rgb v) const { return {b + v.b, g + v.g, r + v.r}; }
    Rgb operator-(Rgb v) const { return {b - v.b, g - v.g, r - v.r}; }
    Rgb operator*(double v) const { return {b * v, g * v, r * v}; }
    double Error(Rgb v) const { return std::abs(b - v.b) + std::abs(g - v.g) + std::abs(r - v.r); }
};
struct Sample { double x{}, y{}; Rgb color; };
struct Edge { int side{}, index{}, count{}; std::array<Sample, 3> samples{}; };
bool OnEdge(const Edge& edge, int width, int height) {
    return edge.index >= 0 && edge.index < (edge.side < 2 ? height : width);
}
using Model = std::function<Rgb(double, double)>;

double Median(std::vector<double> values) {
    if (values.empty()) return 0;
    std::sort(values.begin(), values.end());
    return (values[(values.size() - 1) / 2] + values[values.size() / 2]) * .5;
}
template<class Projection>
double Median(std::span<const Sample> samples, Projection project) {
    std::vector<double> values;
    values.reserve(samples.size());
    for (const auto& p : samples) values.push_back(project(p));
    return Median(std::move(values));
}
Rgb MedianColor(std::span<const Sample> samples) {
    return {Median(samples, [](auto& p) { return p.color.b; }),
        Median(samples, [](auto& p) { return p.color.g; }), Median(samples, [](auto& p) { return p.color.r; })};
}
Rgb Blend(Rgb a, Rgb b, double fraction) { return a + (b - a) * std::clamp(fraction, 0.0, 1.0); }
std::vector<Rgb> Complete(const std::vector<std::optional<Rgb>>& profile) {
    const size_t first = std::find_if(profile.begin(), profile.end(), [](const auto& c) { return c.has_value(); }) -
        profile.begin();
    if (first == profile.size()) return {};
    std::vector<Rgb> values(profile.size(), *profile[first]);
    size_t previous = first;
    for (size_t next = first + 1; next < profile.size(); ++next) {
        if (!profile[next]) continue;
        for (size_t i = previous + 1; i <= next; ++i)
            values[i] = Blend(values[previous], *profile[next], double(i - previous) / double(next - previous));
        previous = next;
    }
    std::fill(values.begin() + previous + 1, values.end(), values[previous]);
    return values;
}
Model Plane(std::span<const Sample> samples) {
    if (samples.size() < 3) return {};
    double cx{}, cy{}, xx{}, yy{}, xy{};
    Rgb sum{}, xc{}, yc{};
    for (const auto& p : samples) { cx += p.x; cy += p.y; sum = sum + p.color; }
    cx /= double(samples.size());
    cy /= double(samples.size());
    for (const auto& p : samples) {
        double x = p.x - cx, y = p.y - cy;
        xx += x * x; yy += y * y; xy += x * y;
        xc = xc + p.color * x;
        yc = yc + p.color * y;
    }
    const double det = xx * yy - xy * xy;
    if (det <= 1e-8) return {};
    const auto a = (xc * yy - yc * xy) * (1 / det), b = (yc * xx - xc * xy) * (1 / det);
    const auto mean = sum * (1.0 / double(samples.size()));
    return [=](double x, double y) { return mean + a * (x - cx) + b * (y - cy); };
}
std::array<Model, 4> Fit(std::span<const Edge> edges, int width, int height, bool holdOut) {
    std::array<std::vector<std::optional<Rgb>>, 4> profiles;
    // Extend profiles across corners for validation just beyond the box.
    for (int side = 0; side < 4; ++side) profiles[side].resize((side < 2 ? height : width) + 6);
    std::vector<Sample> samples;
    for (const auto& edge : edges) {
        std::span values{edge.samples.data(), size_t(std::max(1, edge.count - int(holdOut)))};
        const auto color = MedianColor(values);
        if (OnEdge(edge, width, height))
            samples.push_back({Median(values, [](auto& p) { return p.x; }), Median(values, [](auto& p) { return p.y; }), color});
        profiles[edge.side][edge.index + 3] = color;
    }
    const auto color = MedianColor(samples);
    auto left = Complete(profiles[0]), right = Complete(profiles[1]);
    auto top = Complete(profiles[2]), bottom = Complete(profiles[3]);
    std::array<Model, 4> models{[color](double, double) { return color; }, Plane(samples)};
    if (!left.empty() && !right.empty())
        models[2] = [=, left = std::move(left), right = std::move(right)](double x, double y) {
            const int row = std::clamp(int(y) + 3, 0, height + 5);
            return Blend(left[row], right[row], (x + 1) / (width + 1));
        };
    if (!top.empty() && !bottom.empty())
        models[3] = [=, top = std::move(top), bottom = std::move(bottom)](double x, double y) {
            const int col = std::clamp(int(x) + 3, 0, width + 5);
            return Blend(top[col], bottom[col], (y + 1) / (height + 1));
        };
    return models;
}
}

void FillBackground(const Image& source, RECT box, std::span<const RECT> masks, Image& tile) {
    const int width = Width(box), height = Height(box);
    RECT perimeter = box;
    InflateRect(&perimeter, 3, 3);
    std::vector<RECT> exclusions;
    for (const auto mask : masks) {
        const auto overlap = IntersectPixels(mask, perimeter);
        if (!IsRectEmpty(&overlap)) exclusions.push_back(overlap);
    }
    std::vector<Edge> edges;
    for (int side = 0; side < 4; ++side)
        for (int i = -3; i < (side < 2 ? height : width) + 3; ++i) {
            Edge edge{side, i};
            for (int d = 1; d <= 3; ++d) {
                const int x = side == 0 ? -d : side == 1 ? width - 1 + d : i;
                const int y = side == 2 ? -d : side == 3 ? height - 1 + d : i;
                const POINT sample{box.left + x, box.top + y};
                if (UINT(sample.x) >= source.width || UINT(sample.y) >= source.height ||
                    std::any_of(exclusions.begin(), exclusions.end(), [&](RECT mask) { return PtInRect(&mask, sample); })) continue;
                const auto p = source.pixels.data() + (size_t(sample.y) * source.width + sample.x) * 4;
                edge.samples[edge.count++] = {double(x), double(y), {double(p[0]), double(p[1]), double(p[2])}};
            }
            if (edge.count) edges.push_back(edge);
        }
    const auto models = Fit(edges, width, height, true);
    double lowest = std::numeric_limits<double>::infinity();
    size_t best = 0;
    for (size_t i = 0; i < models.size(); ++i) {
        if (!models[i]) continue;
        std::vector<double> errors;
        for (const auto& edge : edges) if (edge.count > 1 && OnEdge(edge, width, height)) {
            const auto& p = edge.samples[edge.count - 1];
            errors.push_back(p.color.Error(models[i](p.x, p.y)));
        }
        if (errors.empty()) break;
        const double error = Median(std::move(errors));
        if (error + 1e-8 >= lowest) continue;
        lowest = error;
        best = i;
    }
    const auto model = Fit(edges, width, height, false)[best];
    const auto byte = [](double c) { return BYTE(std::clamp(std::floor(c + .50000001), 0.0, 255.0)); };
    for (int y = 0; y < height; ++y) for (int x = 0; x < width; ++x) {
        const auto color = model(x, y);
        auto p = tile.pixels.data() + (size_t(y) * width + x) * 4;
        p[0] = byte(color.b); p[1] = byte(color.g); p[2] = byte(color.r); p[3] = 255;
    }
}
}
