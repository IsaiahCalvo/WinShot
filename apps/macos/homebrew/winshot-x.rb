cask "winshot-x" do
  version "0.1.0"
  sha256 "77b1833b1a03e0bd50a596c5a2bb94f2071af3cefba719c2abe681e1995c28bc"

  url "https://github.com/IsaiahCalvo/WinShot/releases/download/macos-v#{version}/WinShot-X-macOS-arm64.dmg"
  name "WinShot X"
  desc "Screen capture, annotation, and recording"
  homepage "https://github.com/IsaiahCalvo/WinShot"

  depends_on arch: :arm64
  depends_on macos: ">= :sequoia"

  app "WinShot X.app"

  uninstall quit:      "com.kalvoe.winshotx",
            launchctl: "com.kalvoe.winshotx.login",
            delete:    "~/Library/LaunchAgents/com.kalvoe.winshotx.login.plist"

  zap trash: [
    "~/Library/Application Support/WinShotX",
    "~/Library/Caches/com.kalvoe.winshotx",
    "~/Library/Preferences/com.kalvoe.winshotx.plist",
    "~/Library/Saved Application State/com.kalvoe.winshotx.savedState",
  ]
end
