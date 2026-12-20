# Publish WinShot X for macOS

Use a clean, pushed release commit with a higher `CFBundleVersion` in
`Info.plist` than the previous release. Run these three steps from `apps/macos` on
Apple silicon. Set `tag` to the new release tag, `TAP_DIR` to the local checkout of
the published tap, and `SPARKLE_SIGN_UPDATE` to Sparkle 2's
`bin/sign_update`. Keep the Sparkle signing key in Keychain, or point
`SPARKLE_ED_KEY_FILE` to a protected file outside the project.

Set the repository's GitHub Actions secrets before tagging. The workflow needs
`DEVELOPER_ID_APP` (a **Developer ID Application** identity),
`MACOS_CERTIFICATE_P12_BASE64`, `MACOS_CERTIFICATE_PASSWORD`,
`MACOS_NOTARY_KEY_ID`, `MACOS_NOTARY_ISSUER`, and `MACOS_NOTARY_KEY_BASE64`.
It signs the app and DMG with Developer ID, submits the DMG to Apple, staples the
ticket, checks the final digest, and publishes the DMG, checksum, and cask.

1. Start the signed release for the current commit.

   ```sh
   git tag "$tag" && git push origin "refs/tags/$tag"
   ```

2. After the tag workflow's **publish** job passes, fetch and verify its assets.

   ```sh
   release_dir="dist/$tag" && mkdir -p "$release_dir" && gh release download "$tag" --repo IsaiahCalvo/WinShot --dir "$release_dir" --pattern 'WinShot-X-macOS-arm64.dmg*' --pattern 'winshot-x.rb' && (cd "$release_dir" && shasum -a 256 -c WinShot-X-macOS-arm64.dmg.sha256 && xcrun stapler validate WinShot-X-macOS-arm64.dmg)
   ```

3. Sign the published DMG for Sparkle, upload the feed, then publish the cask in
   the tap. Start with a clean tap checkout on its publishing branch.

   ```sh
   scripts/generate-appcast.sh "$tag" "$release_dir/WinShot-X-macOS-arm64.dmg" "$release_dir/appcast.xml" && gh release upload "$tag" "$release_dir/appcast.xml" --repo IsaiahCalvo/WinShot && install -m 644 "$release_dir/winshot-x.rb" "$TAP_DIR/Casks/winshot-x.rb" && ruby -c "$TAP_DIR/Casks/winshot-x.rb" && git -C "$TAP_DIR" add Casks/winshot-x.rb && git -C "$TAP_DIR" commit -m "Publish WinShot X ${tag#macos-v}" && git -C "$TAP_DIR" push
   ```

Check the GitHub release asset URL and install from the published tap on a test
Mac. The appcast supplies signed release metadata. In-app updates require a
future WinShot build that embeds Sparkle and sets `SUFeedURL` and `SUPublicEDKey`.

For a local distribution rehearsal, run `DEVELOPER_ID_APP="Developer ID Application: …" NOTARY_PROFILE=winshot-release WINSHOT_RELEASE_VERSION="${tag#macos-v}" scripts/build-dmg.sh`. Create the `winshot-release` profile with `xcrun notarytool store-credentials` first.
