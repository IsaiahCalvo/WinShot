# Third-party notices

WinShot is open source under the MIT License. The desktop app has no external
NuGet package dependencies. It uses the .NET 8 Desktop Runtime and Windows APIs.
Self-contained builds include the runtime license files and notices in the
licenses folder alongside the WinShot license.

## Microsoft PowerToys

The edge detection in EdgeSnap.cs adapts the Measure Tool algorithm from
[Microsoft PowerToys](https://github.com/microsoft/PowerToys) under the MIT License.

Copyright (c) Microsoft Corporation.

Permission is hereby granted, free of charge, to any person obtaining a copy of
this software and associated documentation files (the "Software"), to deal in
the Software without restriction, including without limitation the rights to
use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of
the Software, and to permit persons to whom the Software is furnished to do so,
subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS
FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR
COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER
IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN
CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

## Icons, sound and fonts

WinShot ships no third-party icon art. WinShot generates the shutter sounds
and uses the fonts installed with Windows.

## Source and test references

Survey and WinShot share an author. The annotation tools reuse Survey code.
ShareX served as a behavior reference. WinShot includes no ShareX code.

The test project uses Microsoft.NET.Test.Sdk, System.Text.Json, ZXing.Net,
xUnit and its Visual Studio runner. These test dependencies stay out of
the desktop distribution.

The browser extension distributes its own THIRD_PARTY_NOTICES.md with the
BSD 3-Clause license for the code adapted from Snapzy.
