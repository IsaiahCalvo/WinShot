#include "native.hpp"
#include "rust_core.hpp"
#include "graphics.hpp"
#include "settings.hpp"
#include <cstdio>
#include <array>
#include <algorithm>
#include <string_view>
#include <cstring>
#include <utility>

namespace ws {
namespace {
struct Result {
    HRESULT error{S_OK};
    template<class Function> void Run(Function&& action) {
        try { action(); }
        catch (HRESULT hr) { error = hr; }
        catch (...) { error = E_FAIL; }
    }
    void Print(FILE* out, const char* name) const {
        fprintf(out, "\"%s\": {\"ok\": %s, \"hresult\": \"0x%08lx\"}", name,
            SUCCEEDED(error) ? "true" : "false", static_cast<unsigned long>(error));
    }
};
void Samples(FILE* file, const char* name, const std::vector<double>& values) {
    fprintf(file, "\"%s\": [", name);
    for (size_t i = 0; i < values.size(); ++i) fprintf(file, "%s%.4f", i ? ", " : "", values[i]);
    fprintf(file, "]");
}
void CropFixture(ID3D11Device* device, ID3D11DeviceContext* context) {
    Desktop synthetic;
    synthetic.bounds = {-2,-1,2,1};
    for (LONG i = 0; i < 2; ++i) {
        const std::uint32_t bgra = i == 0 ? 0x00ff0000 : 0x000000ff;
        const std::array<std::uint32_t, 4> colors{bgra,bgra,bgra,bgra};
        Display display;
        display.device = device;
        display.context = context;
        display.bounds = {-2 + i*2,-1,i*2,1};
        display.snapshot = Texture(device, 2, 2, DXGI_FORMAT_B8G8R8A8_UNORM, D3D11_BIND_SHADER_RESOURCE);
        context->UpdateSubresource(display.snapshot.Get(), 0, nullptr, colors.data(), 8, 0);
        synthetic.displays.push_back(std::move(display));
    }
    auto crop = synthetic.Crop({-1,-1,1,0});
    if (crop.width != 2 || crop.height != 1 || crop.pixels != std::vector<std::uint8_t>{0,0,255,255,255,0,0,255})
        Check(E_FAIL);
    if (!ColorAt(crop).starts_with(L"#FF0000")) Check(E_FAIL);
    const auto png = EncodePng(crop);
    const std::array<std::uint8_t, 8> signature{137,80,78,71,13,10,26,10};
    if (png.size() < signature.size() || !std::equal(signature.begin(), signature.end(), png.begin())) Check(E_FAIL);
}
#ifdef WINSHOT_USE_RUST_CORE
void TestCoreBridge() {
    constexpr UINT w = 192, h = 110, offset = 40;
    Image first{w, h, std::vector<BYTE>(w * h * 4)}, next = first;
    uint32_t state = 41;
    for (UINT y = 0; y < h + offset; ++y) for (UINT x = 0; x < w; ++x) {
        state ^= state << 13;
        state ^= state >> 17;
        state ^= state << 5;
        if (y < h) memcpy(first.pixels.data() + (y * w + x) * 4, &state, 4);
        if (y >= offset) memcpy(next.pixels.data() + ((y - offset) * w + x) * 4, &state, 4);
    }
    struct Scroll {
        winshot_scroll_handle* value{};
        ~Scroll() { winshot_scroll_free(value); }
    } scroll;
    struct Project {
        winshot_project_handle* value{};
        ~Project() { winshot_project_free(value); }
    } project, reopened;
    struct Raster {
        winshot_raster value{};
        ~Raster() { winshot_buffer_free(value.buffer); }
    } raster;
    int32_t shift{};
    if (winshot_scroll_begin(CoreImage(first), WINSHOT_VERTICAL, 1024 * 1024, &scroll.value) != WINSHOT_OK ||
        winshot_scroll_feed(scroll.value, CoreImage(next), &shift) != WINSHOT_OK || shift != offset ||
        winshot_scroll_finish(std::exchange(scroll.value, nullptr), &raster.value) != WINSHOT_OK ||
        raster.value.height != h + offset || raster.value.width != w) Check(E_FAIL);
    CoreBuffer saved, flattened, webp, gif;
    if (winshot_project_new(CoreImage(first), &project.value) != WINSHOT_OK ||
        winshot_project_save(project.value, &saved.value) != WINSHOT_OK ||
        winshot_project_load(saved.value.data, saved.value.len, &reopened.value) != WINSHOT_OK ||
        winshot_project_flatten(reopened.value, 0, &flattened.value) != WINSHOT_OK ||
        winshot_pixels_encode(CoreImage(first), WINSHOT_LOSSLESS_WEBP, &webp.value) != WINSHOT_OK ||
        webp.value.len < 12 || memcmp(webp.value.data + 8, "WEBP", 4)) Check(E_FAIL);
    const uint16_t delays[]{8, 8, 8};
    if (winshot_gif_timeline(delays, std::size(delays), 0, 2, {8,1,1,1}, &gif.value) != WINSHOT_OK ||
        gif.value.len != 24) Check(E_FAIL);
}
#endif
}
int SelfTest(const wchar_t* report, const wchar_t* video) {
    FILE* out{};
    if (_wfopen_s(&out, report, L"wb")) return 10;
    Desktop desktop;
    ComPtr<ID3D11Device> gpu;
    ComPtr<ID3D11DeviceContext> context;
    Result nativeDevice, duplication, overlay, crop, rotation, editor, ocr, recording, color, redactions, wgc, aspects;
    Result editorTools, composition, magnifierPrivacy, imageFiles, uri, history, gif, videoEdit;
    Result selectorGeometry, selectorActions, cardLayout, editorHandles, audioMix, cardVisual, editorVisual, hudVisual, settings, settingsVisual, historyVisual;
    std::vector<double> captureSamples, reconnectSamples, uncachedAcquireSamples, cropSamples, overlaySamples, warmFreezeSamples;
    double coldOverlayMs{};
    unsigned warmFreshCount{};
    EncodeResult encode{};
    double editorMs{};
    unsigned waitTimeouts{}, monitorCount{};
    nativeDevice.Run([&] {
        Check(D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr,
            D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT,
            nullptr, 0, D3D11_SDK_VERSION, &gpu, nullptr, &context));
    });
    auto requireDevice = [&] { Check(nativeDevice.error); };
    recording.Run([&] { encode = TestRecorder(video, 120); });
    crop.Run([&] { requireDevice(); CropFixture(gpu.Get(), context.Get()); });
    rotation.Run([&] { requireDevice(); TestRotation(gpu.Get(), context.Get()); });
    duplication.Run([&] {
        desktop.Initialize();
        monitorCount = static_cast<unsigned>(desktop.displays.size());
        desktop.Freeze(250, false);
        for (unsigned attempt = 0; attempt < 40 && uncachedAcquireSamples.size() < 20; ++attempt) {
            const auto start = Now();
            try { desktop.Freeze(35, false); }
            catch (HRESULT hr) {
                if (hr != DXGI_ERROR_WAIT_TIMEOUT) throw;
                ++waitTimeouts;
                continue;
            }
            uncachedAcquireSamples.push_back(Milliseconds(start));
        }
        for (unsigned run = 0; run < 20; ++run) {
            const auto reconnect = Now();
            desktop.ReopenDuplication();
            reconnectSamples.push_back(Milliseconds(reconnect));
            const auto start = Now();
            desktop.Freeze(250, false);
            captureSamples.push_back(Milliseconds(start));
            auto b = desktop.displays.front().bounds;
            const RECT region{b.left, b.top, b.left + (std::min)(400, Width(b)),
                b.top + (std::min)(400, Height(b))};
            const auto read = Now();
            auto image = desktop.Crop(region);
            if (image.pixels.empty()) Check(E_FAIL);
            cropSamples.push_back(Milliseconds(read));
        }
        if (captureSamples.size() != 20) Check(DXGI_ERROR_WAIT_TIMEOUT);
    });
    overlay.Run([&] {
        if (desktop.displays.empty()) Check(DXGI_ERROR_NOT_FOUND);
        for (const auto& display : desktop.displays) if (!display.snapshot) Check(E_UNEXPECTED);
        coldOverlayMs = TestOverlay(desktop);
        for (int i = 0; i < 20; ++i) {
            const auto start = Now();
            if (desktop.Freeze(0, false)) ++warmFreshCount;
            warmFreezeSamples.push_back(Milliseconds(start));
            overlaySamples.push_back(TestOverlay(desktop));
        }
    });
    editor.Run([&] { requireDevice(); editorMs = TestEditor(gpu.Get()); });
    ocr.Run([&] { requireDevice(); TestOcr(gpu.Get()); });
    color.Run(TestCaptureActions);
    aspects.Run(TestRecordingAspects);
    redactions.Run([&] { requireDevice(); TestRedactions(gpu.Get()); });
    wgc.Run([&] {
        if (desktop.displays.empty()) Check(E_FAIL);
        auto display = desktop.displays.front();
        display.snapshot.Reset();
        auto stream = OpenWgc(display);
        const auto start = Now();
        while (!PollWgc(*stream, display)) {
            if (Milliseconds(start) > 1500) Check(HRESULT_FROM_WIN32(ERROR_TIMEOUT));
            Sleep(5);
        }
        if (!display.snapshot || std::string_view(display.backend) != "wgc") Check(E_FAIL);
    });
    editorTools.Run([&] { requireDevice(); TestEditorTools(gpu.Get()); });
    composition.Run([&] { requireDevice(); TestEditorComposition(gpu.Get()); });
    magnifierPrivacy.Run([&] { requireDevice(); TestEditorPrivacy(gpu.Get()); });
    imageFiles.Run([&] { TestImageFiles(report); });
    uri.Run(TestEditRoute);
    history.Run(TestHistoryModel);
    gif.Run([&] { TestGifEdit(report); });
    videoEdit.Run([&] { Check(recording.error); TestVideoEdit(video); });
    selectorGeometry.Run(TestSelectorGeometry);
    selectorActions.Run(TestSelectorActions);
    cardLayout.Run(TestCardLayout);
    editorHandles.Run(TestEditorHandles);
    audioMix.Run(TestRecordingAudioMix);
    settings.Run(TestSettings);
    const auto proof = [&](const Image& image, UINT w, UINT h) {
        if (image.width != w || image.height != h || image.pixels.size() != size_t(w)*h*4) Check(E_FAIL);
        const auto first = image.pixels.data();
        size_t differences{};
        for (size_t i = 0; i < image.pixels.size(); i += 4)
            if (memcmp(first,image.pixels.data()+i,3)) ++differences;
        if (differences < size_t(w)*h/10) Check(E_FAIL);
    };
    const auto expectPixel = [](const Image& image,UINT x,UINT y,uint32_t rgb) {
        const auto offset=(size_t(y)*image.width+x)*4;
        if (image.pixels[offset]!=BYTE(rgb) || image.pixels[offset+1]!=BYTE(rgb>>8) ||
            image.pixels[offset+2]!=BYTE(rgb>>16)) Check(E_FAIL);
    };
    cardVisual.Run([&] {
        requireDevice();
        const auto card=CardVisual(gpu.Get(),false);
        proof(card,192,120);
        const auto picker=CardVisual(gpu.Get(),true);
        proof(picker,440,259);
        expectPixel(picker,27,130,0xFFA020);
        expectPixel(picker,380,196,0x38383B);
    });
    editorVisual.Run([&] {
        requireDevice();
        const auto editor=EditorVisual(gpu.Get());
        proof(editor,1288,783);
        expectPixel(editor,4,20,0x262628);
        expectPixel(editor,10,400,0x1C1C1E);
        expectPixel(editor,53,761,0x0A73E0);
    });
    hudVisual.Run([&] {
        requireDevice();
        const auto hud=RecorderVisual(gpu.Get());
        proof(hud,600,294);
        expectPixel(hud,79,96,0x1C1C1E);
        expectPixel(hud,371,157,0x38383B);
        expectPixel(hud,371,189,0x0A84FF);
    });
    settingsVisual.Run([&] {
        requireDevice();
        const auto image=SettingsVisual(gpu.Get());
        proof(image,660,720);
        expectPixel(image,200,166,0x0A84FF);
        expectPixel(image,176,533,0x0A84FF);
        expectPixel(image,589,647,0x0A73E0);
    });
    historyVisual.Run([&] {
        requireDevice();
        TestHistoryBulkSelection();
        const auto image=HistoryVisual(gpu.Get());
        proof(image,1200,760);
        expectPixel(image,30,80,0x0A73E0);
        expectPixel(image,43,245,0x1959A8);
    });
#ifdef WINSHOT_USE_RUST_CORE
    Result core, editableProject;
    core.Run(TestCoreBridge);
    editableProject.Run([&] { requireDevice(); TestEditableProject(gpu.Get()); });
#endif
    fprintf(out, "{\n  \"monitor_count\": %u,\n  \"rust_core_abi\": %u,\n  \"checks\": {\n    ", monitorCount, CoreVersion());
    nativeDevice.Print(out, "hardware_d3d11");
    fprintf(out, ",\n    "); crop.Print(out, "negative_origin_crop_hex_and_png");
    fprintf(out, ",\n    "); rotation.Print(out, "synthetic_gpu_portrait_rotation");
    fprintf(out, ",\n    "); duplication.Print(out, "dxgi_20_frames_with_reopen");
    fprintf(out, ",\n    "); overlay.Print(out, "dcomp_hidden_commit");
    fprintf(out, ",\n    "); editor.Print(out, "d2d_fixture_and_opaque_pixel");
    fprintf(out, ",\n    "); ocr.Print(out, "ocr_horizontal_and_rotated_fixture");
    fprintf(out, ",\n    "); recording.Print(out, "mf_hardware_h264_aac_4k60");
    fprintf(out, ",\n    "); color.Print(out, "native_four_format_color_picker");
    fprintf(out, ",\n    "); redactions.Print(out, "flattened_redaction_pixels_and_png_chunks");
    fprintf(out, ",\n    "); wgc.Print(out, "wgc_monitor_gpu_frame");
    fprintf(out, ",\n    "); aspects.Print(out, "recording_13_aspects_and_freeform");
    fprintf(out, ",\n    "); editorTools.Print(out, "d2d_paths_counters_erasers_undo_redo");
    fprintf(out, ",\n    "); composition.Print(out, "d2d_image_layer_spotlight_background_crop");
    fprintf(out, ",\n    "); magnifierPrivacy.Print(out, "d2d_magnifier_does_not_duplicate_redacted_pixels");
    fprintf(out, ",\n    "); imageFiles.Print(out, "wic_image_import_round_trip");
    fprintf(out, ",\n    "); uri.Print(out, "local_edit_and_history_url_routes");
    fprintf(out, ",\n    "); history.Print(out, "local_history_order_deduplication_and_limit");
    fprintf(out, ",\n    "); gif.Print(out, "gif_ping_pong_loop_cumulative_delay_and_decode");
    fprintf(out, ",\n    "); videoEdit.Print(out, "video_preview_trim_resolution_fps_and_audio");
    fprintf(out, ",\n    "); selectorGeometry.Print(out, "selector_resize_and_move_across_negative_origin");
    fprintf(out, ",\n    "); selectorActions.Print(out, "selector_action_bar_hit_and_copy");
    fprintf(out, ",\n    "); cardLayout.Print(out, "card_hit_targets_and_recent_swatches");
    fprintf(out, ",\n    "); editorHandles.Print(out, "editor_bend_endpoint_resize_and_hit_testing");
    fprintf(out, ",\n    "); audioMix.Print(out, "recorder_hud_targets_and_saturating_mix");
    fprintf(out, ",\n    "); cardVisual.Print(out, "offscreen_quick_access_and_color_picker");
    fprintf(out, ",\n    "); editorVisual.Print(out, "offscreen_editor_toolbar_and_document");
    fprintf(out, ",\n    "); hudVisual.Print(out, "offscreen_recording_hud");
    fprintf(out, ",\n    "); settings.Print(out, "settings_hotkey_and_filename_template");
    fprintf(out, ",\n    "); settingsVisual.Print(out, "offscreen_general_settings_and_capture_matrix");
    fprintf(out, ",\n    "); historyVisual.Print(out, "history_bulk_selection_and_render");
#ifdef WINSHOT_USE_RUST_CORE
    fprintf(out, ",\n    "); core.Print(out, "rust_scroll_document_webp_gif_bridge");
    fprintf(out, ",\n    "); editableProject.Print(out, "rust_v1_project_editable_round_trip");
#endif
    fprintf(out, "\n  },\n  ");
    Samples(out, "fresh_dxgi_capture_ms", captureSamples);
    fprintf(out, ",\n  "); Samples(out, "reopen_dxgi_duplication_ms", reconnectSamples);
    fprintf(out, ",\n  "); Samples(out, "continuous_fresh_dxgi_ms", uncachedAcquireSamples);
    fprintf(out, ",\n  "); Samples(out, "warm_snapshot_poll_ms", warmFreezeSamples);
    fprintf(out, ",\n  "); Samples(out, "selected_crop_readback_ms", cropSamples);
    fprintf(out, ",\n  "); Samples(out, "hidden_dcomp_commit_ms", overlaySamples);
    fprintf(out, ",\n  \"continuous_fresh_dxgi_timeout_count\": %u,\n  \"warm_snapshot_poll_fresh_count\": %u,"
        "\n  \"first_hidden_dcomp_commit_ms\": %.4f,\n  \"d2d_render_and_pixel_fence_mean_ms\": %.4f,\n",
        waitTimeouts, warmFreshCount, coldOverlayMs, editorMs);
    fprintf(out, "  \"mf_encode\": {\"frames\": %u, \"width\": 3840, \"height\": 2160, \"target_fps\": 60,"
        " \"fps_including_finalize\": %.3f, \"process_cpu_percent_of_one_core\": %.3f, \"hardware_verified\": %s,"
        " \"gpu_fixture_wall_ms\": %.3f, \"gpu_fixture_process_cpu_ms\": %.3f, \"video_submit_wall_ms\": %.3f,"
        " \"audio_submit_wall_ms\": %.3f, \"finalize_wall_ms\": %.3f, \"fps_excluding_finalize\": %.3f,"
        " \"sample_allocate_wall_ms\": %.3f, \"gpu_conversion_submit_wall_ms\": %.3f, \"video_writer_wall_ms\": %.3f}\n}\n",
        encode.frames, encode.fps, encode.cpuPercent, encode.hardware ? "true" : "false",
        encode.fixtureMs, encode.fixtureCpuMs, encode.frameSubmitMs, encode.audioSubmitMs, encode.finalizeMs,
        encode.frameSubmitMs > 0 ? 1000 * encode.frames / (encode.frameSubmitMs + encode.audioSubmitMs) : 0,
        encode.sampleAllocateMs, encode.gpuConversionSubmitMs, encode.videoWriterMs);
    fclose(out);
#ifdef WINSHOT_USE_RUST_CORE
    if (FAILED(core.error) || FAILED(editableProject.error)) return 11;
#endif
    return FAILED(nativeDevice.error) || FAILED(duplication.error) || FAILED(overlay.error) || FAILED(crop.error) ||
        FAILED(rotation.error) ||
        FAILED(editor.error) || FAILED(ocr.error) || FAILED(recording.error) ||
        FAILED(color.error) || FAILED(redactions.error) || FAILED(wgc.error) || FAILED(aspects.error) ||
        FAILED(editorTools.error) || FAILED(composition.error) || FAILED(magnifierPrivacy.error) ||
        FAILED(imageFiles.error) || FAILED(uri.error) || FAILED(history.error) || FAILED(gif.error) ||
        FAILED(videoEdit.error) || FAILED(selectorGeometry.error) || FAILED(selectorActions.error) ||
        FAILED(cardLayout.error) || FAILED(editorHandles.error) || FAILED(audioMix.error) ||
        FAILED(cardVisual.error) || FAILED(editorVisual.error) || FAILED(hudVisual.error) || FAILED(settings.error) || FAILED(settingsVisual.error) || FAILED(historyVisual.error) ? 11 : 0;
}
}
