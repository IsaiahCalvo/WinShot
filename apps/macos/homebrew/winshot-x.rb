cask "winshot-x" do
  version "0.1.0"
  sha256 "d4ca6c1c694e5acc4acf1b5d0775df4913bd1b16fa704d2cbf4482f278986f46"

  url "https://github.com/IsaiahCalvo/WinShot/releases/download/macos-v#{version}/WinShot-X-macOS-arm64.dmg"
  name "WinShot X"
  desc "Screen capture, annotation, and recording"
  homepage "https://github.com/IsaiahCalvo/WinShot"

  depends_on arch: :arm64
  depends_on macos: ">= :sequoia"

  app "WinShot X.app"
end
