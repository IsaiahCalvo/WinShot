#include "native.hpp"
#include <shlobj.h>
#include <ole2.h>
#include <wrl/implements.h>
#include <cstring>
#include <limits>

namespace ws {
namespace {
using Microsoft::WRL::ClassicCom;
using Microsoft::WRL::RuntimeClass;
using Microsoft::WRL::RuntimeClassFlags;
using Microsoft::WRL::Make;
struct DragSource final : RuntimeClass<RuntimeClassFlags<ClassicCom>,IDropSource> {
    HRESULT STDMETHODCALLTYPE QueryContinueDrag(BOOL escape,DWORD) override {
        // The button is pressed on the card's thread before the OLE thread exists.
        if (escape || GetAsyncKeyState(VK_ESCAPE)<0) return DRAGDROP_S_CANCEL;
        return GetAsyncKeyState(VK_LBUTTON)<0 ? S_OK : DRAGDROP_S_DROP;
    }
    HRESULT STDMETHODCALLTYPE GiveFeedback(DWORD) override { return DRAGDROP_S_USEDEFAULTCURSORS; }
};
struct DragInput {
    DWORD current=GetCurrentThreadId(), owner{};
    bool attached{};
    explicit DragInput(HWND card) {
        if (!card) return;
        owner=GetWindowThreadProcessId(card,nullptr);
        if (!owner || owner==current) return;
        MSG message{};
        PeekMessageW(&message,nullptr,0,0,PM_NOREMOVE);
        attached=AttachThreadInput(current,owner,TRUE)!=FALSE;
    }
    ~DragInput() { if (attached) AttachThreadInput(current,owner,FALSE); }
};
struct PngFile final : RuntimeClass<RuntimeClassFlags<ClassicCom>,IDataObject> {
    FORMATETC descriptor{static_cast<CLIPFORMAT>(RegisterClipboardFormatW(CFSTR_FILEDESCRIPTORW)),
        nullptr,DVASPECT_CONTENT,-1,TYMED_HGLOBAL};
    FORMATETC contents{static_cast<CLIPFORMAT>(RegisterClipboardFormatW(CFSTR_FILECONTENTS)),
        nullptr,DVASPECT_CONTENT,0,TYMED_ISTREAM};
    std::vector<BYTE> png;
    std::wstring name;
    HRESULT STDMETHODCALLTYPE QueryGetData(FORMATETC* format) override {
        if (!format) return E_POINTER;
        if (format->dwAspect != DVASPECT_CONTENT) return DV_E_DVASPECT;
        const FORMATETC* match = format->cfFormat == descriptor.cfFormat ? &descriptor :
            format->cfFormat == contents.cfFormat ? &contents : nullptr;
        if (!match) return DV_E_FORMATETC;
        if (!(format->tymed & match->tymed)) return DV_E_TYMED;
        if (format->lindex != match->lindex && !(match == &contents && format->lindex == -1)) return DV_E_LINDEX;
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE GetData(FORMATETC* format,STGMEDIUM* medium) override {
        if (!medium) return E_POINTER;
        const HRESULT result = QueryGetData(format);
        if (FAILED(result)) return result;
        *medium = {};
        if (format->cfFormat == descriptor.cfFormat) {
            const auto memory = GlobalAlloc(GMEM_MOVEABLE | GMEM_ZEROINIT,sizeof(FILEGROUPDESCRIPTORW));
            if (!memory) return E_OUTOFMEMORY;
            auto info = static_cast<FILEGROUPDESCRIPTORW*>(GlobalLock(memory));
            if (!info) { GlobalFree(memory); return E_OUTOFMEMORY; }
            info->cItems = 1;
            auto& file = info->fgd[0];
            file.dwFlags = FD_ATTRIBUTES | FD_FILESIZE | FD_PROGRESSUI;
            file.dwFileAttributes = FILE_ATTRIBUTE_NORMAL;
            file.nFileSizeLow = DWORD(png.size());
            file.nFileSizeHigh = DWORD(uint64_t(png.size())>>32);
            wcsncpy_s(file.cFileName,name.c_str(),_TRUNCATE);
            GlobalUnlock(memory);
            medium->tymed = TYMED_HGLOBAL;
            medium->hGlobal = memory;
            return S_OK;
        }
        if (png.size() > std::numeric_limits<ULONG>::max()) return E_OUTOFMEMORY;
        ComPtr<IStream> stream;
        HRESULT hr = CreateStreamOnHGlobal(nullptr,TRUE,&stream);
        if (SUCCEEDED(hr)) hr = stream->Write(png.data(),ULONG(png.size()),nullptr);
        if (SUCCEEDED(hr)) hr = stream->Seek({},STREAM_SEEK_SET,nullptr);
        if (FAILED(hr)) return hr;
        medium->tymed = TYMED_ISTREAM;
        medium->pstm = stream.Detach();
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE EnumFormatEtc(DWORD direction,IEnumFORMATETC** formats) override {
        if (direction != DATADIR_GET) return E_NOTIMPL;
        const FORMATETC entries[]{descriptor,contents};
        return SHCreateStdEnumFmtEtc(2,entries,formats);
    }
    HRESULT STDMETHODCALLTYPE GetDataHere(FORMATETC*,STGMEDIUM*) override { return E_NOTIMPL; }
    HRESULT STDMETHODCALLTYPE GetCanonicalFormatEtc(FORMATETC*,FORMATETC* out) override {
        if (!out) return E_POINTER;
        out->ptd = nullptr;
        return DATA_S_SAMEFORMATETC;
    }
    HRESULT STDMETHODCALLTYPE SetData(FORMATETC*,STGMEDIUM*,BOOL) override { return E_NOTIMPL; }
    HRESULT STDMETHODCALLTYPE DAdvise(FORMATETC*,DWORD,IAdviseSink*,DWORD*) override { return OLE_E_ADVISENOTSUPPORTED; }
    HRESULT STDMETHODCALLTYPE DUnadvise(DWORD) override { return OLE_E_ADVISENOTSUPPORTED; }
    HRESULT STDMETHODCALLTYPE EnumDAdvise(IEnumSTATDATA**) override { return OLE_E_ADVISENOTSUPPORTED; }
};
struct Transfer {
    std::vector<BYTE> png;
    std::wstring name;
    HWND window{};
    UINT done{};
    UINT_PTR id{};
    ComPtr<PngFile> File() {
        auto file=Make<PngFile>();
        if (!file) Check(E_OUTOFMEMORY);
        file->png=std::move(png);
        file->name=std::move(name);
        return file;
    }
    static DWORD WINAPI Run(void* data) {
        std::unique_ptr<Transfer> transfer(static_cast<Transfer*>(data));
        auto result=FileDragResult::Failed;
        const auto initialized=OleInitialize(nullptr);
        if (SUCCEEDED(initialized)) {
            try {
                ComPtr<IDataObject> file;
                if (transfer->window) file=ShellFileData(transfer->name.c_str());
                else file=transfer->File();
                auto source=Make<DragSource>();
                if (!source) Check(E_OUTOFMEMORY);
                result=FileDragResult::Canceled;
                if (GetAsyncKeyState(VK_LBUTTON)<0) {
                    const DragInput input(transfer->window);
                    DWORD effect{};
                    const auto status=DoDragDrop(file.Get(),source.Get(),DROPEFFECT_COPY,&effect);
                    if (FAILED(status)) result=FileDragResult::Failed;
                    if (status==DRAGDROP_S_DROP && (effect&DROPEFFECT_COPY)) result=FileDragResult::Copied;
                }
            } catch (...) {}
            OleUninitialize();
        }
        if (transfer->done) PostMessageW(transfer->window,transfer->done,transfer->id,LPARAM(result));
        return 0;
    }
};
void StartTransfer(Transfer transfer) {
    // The capture thread uses WinRT in the MTA. OLE drag and drop requires an STA.
    auto data = new Transfer(std::move(transfer));
    Handle thread(CreateThread(nullptr,0,Transfer::Run,data,0,nullptr));
    if (!thread) {
        delete data;
        Check(HRESULT_FROM_WIN32(GetLastError()));
    }
}
}
void BeginPngDrag(const Image& image, std::wstring name) {
    StartTransfer({EncodePng(image),std::move(name)});
}
void BeginShellFileDrag(std::wstring path, HWND window, UINT done, UINT_PTR id) {
    StartTransfer({{},std::move(path),window,done,id});
}
void TestPngDrag(const Image& image,const std::wstring& name) {
    const auto encoded=EncodePng(image);
    const auto file=Transfer{encoded,name}.File();
    struct Medium { STGMEDIUM value{}; ~Medium(){ ReleaseStgMedium(&value); } };
    Medium description,content;
    Check(file->GetData(&file->descriptor,&description.value));
    const auto descriptor=static_cast<const FILEGROUPDESCRIPTORW*>(GlobalLock(description.value.hGlobal));
    if (!descriptor) Check(E_FAIL);
    const bool named=descriptor->cItems==1 && descriptor->fgd[0].cFileName==name &&
        descriptor->fgd[0].nFileSizeLow==encoded.size() && !descriptor->fgd[0].nFileSizeHigh;
    GlobalUnlock(description.value.hGlobal);
    Check(file->GetData(&file->contents,&content.value));
    std::vector<BYTE> bytes(encoded.size());
    ULONG read{};
    Check(content.value.pstm->Read(bytes.data(),ULONG(bytes.size()),&read));
    if (!named || read!=encoded.size() || bytes!=encoded) Check(E_FAIL);
}
}
