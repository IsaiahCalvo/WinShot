# WinShot shared core ABI v1

The workspace builds an MIT-licensed Rust core and a C ABI for native shells. Project
archives retain editable marks and the source image. The flatten functions return PNG
pixels only. The Rust editor history can also replace its project with the flattened
image and discard the layers and undo history.

From the workspace root on Windows:

```powershell
$env:CARGO_TARGET_DIR = Join-Path $PWD 'crates/winshot-ffi/target'
cargo test --workspace --release --locked
cargo build --workspace --release --locked
& './crates/winshot-ffi/tests/verify-windows.ps1'
cargo run --release --locked -p winshot-core --example microbench
```

Include `winshot_core.h` and link `winshot_ffi.lib` for static linking. For DLL linking
from C or C++, define `WINSHOT_USE_DLL`, link the import library `winshot_ffi.dll.lib`,
and ship `winshot_ffi.dll`. C# can import the same DLL with C calling convention. The
smoke script checks both C link modes and C# P/Invoke on Windows.

On a Mac, build with `cargo build --release --locked -p winshot-ffi`. Add `include/` to
the Swift compiler search paths so Swift can import `WinShotCore`. Link
`libwinshot_ffi.a` or `libwinshot_ffi.dylib` for the target architecture. The core uses
top-down, straight-alpha BGRA8 buffers and the C ABI takes explicit lengths and strides.

Use `winshot_project_flatten_with` to supply native annotation rendering for text,
emoji, callouts, and visual effects that require a shell renderer. The shared
renderer returns `WINSHOT_UNSUPPORTED` if it cannot flatten an annotation. It
does not produce a partially flattened export. The editable v1 archive retains
unknown JSON fields, including those held by the desktop editor.

