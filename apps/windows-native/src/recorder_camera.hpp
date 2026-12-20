#pragma once
#include "native.hpp"
#include <mfidl.h>

namespace ws {
class RecorderCamera;
std::shared_ptr<RecorderCamera> OpenCamera(ID3D11Device* device, IMFDXGIDeviceManager* manager,
    UINT maxWidth, UINT maxHeight);
ID3D11Texture2D* PollCamera(RecorderCamera& camera);
HRESULT ProbeCamera();
}
