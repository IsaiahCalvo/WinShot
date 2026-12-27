# Third-party notices

The shipped WinShot Capture extension includes code adapted from Snapzy. QR decoding uses bundled jsQR and runs locally.

Development and automated verification use:

- Playwright (`@playwright/test`), Apache License 2.0.
- Puppeteer, Apache License 2.0.

Those tools are development-only and are not copied into the extension package.

## Snapzy

The tolerant seam color-difference metric in `src/background.js` is adapted from
Snapzy (https://github.com/duongductrong/Snapzy), © Trong Duong Duc,
licensed under the BSD 3-Clause License. The sticky-element demotion and
last-tile bottom-band composition approach follows techniques from
kidandcat/pic (https://github.com/kidandcat/pic, MIT) and
OpenScreenShot (MIT). ShareX (GPL v3) was reviewed for behavior only; no
ShareX code is included.

BSD 3-Clause License

Copyright (c) 2026, Trong Duong Duc

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

1. Redistributions of source code must retain the above copyright notice, this
   list of conditions and the following disclaimer.

2. Redistributions in binary form must reproduce the above copyright notice,
   this list of conditions and the following disclaimer in the documentation
   and/or other materials provided with the distribution.

3. Neither the name of the copyright holder nor the names of its
   contributors may be used to endorse or promote products derived from
   this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

## jsQR

jsQR 1.4.0 (https://github.com/cozmo/jsQR), by Cosmo Wolfe and contributors,
is distributed under Apache License 2.0. Only the JavaScript module wrapper
is changed. The full license is in `src/vendor/jsqr-LICENSE.txt`.
