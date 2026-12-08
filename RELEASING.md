# First public release

## Release settings

The Xcode project is prepared for **0.1.0 (build 1)**, arm64 only, with a macOS **14.0 deployment target**. A deployment target is not a record of runtime testing. Before publishing, run the app on macOS 14 and record the oldest version that passed the checklist below in the README.

Keep `PRODUCT_BUNDLE_IDENTIFIER` (`com.claudio.cliprewind2`) stable after release. For every distributed build, increase `CURRENT_PROJECT_VERSION`. Use `MARKETING_VERSION` for the user-facing version.

| Release | `MARKETING_VERSION` | `CURRENT_PROJECT_VERSION` | Git tag |
| --- | ---: | ---: | --- |
| First release | 0.1.0 | 1 | `v0.1.0` |
| Bug fix | 0.1.1 | 2 | `v0.1.1` |
| Feature release | 0.2.0 | 3 | `v0.2.0` |

## Before archiving

- [ ] Choose and add a repository license if you want others to have explicit permission to reuse or modify the source. There is currently no `LICENSE` file.
- [ ] Inspect the generated macOS app icon in Finder and in the built app before release.
- [ ] Confirm the app launches and works on macOS 14 and the current macOS version on Apple Silicon. Only list versions you have actually tested.
- [ ] Check the default shortcut, custom shortcut, manual paste without Accessibility permission, automatic paste after granting it, history persistence, pin/delete, duplicates, image/file/folder paste and drag, and Hide secrets both on and off.
- [ ] Verify first-launch Accessibility and Login Items prompts on a clean user account.
- [ ] Record the 20-second demo and add the YouTube and GitHub video links to the README.

The app icon uses the same clock-and-arrow SF Symbol and indigo-to-cyan gradient as the app’s main page. To regenerate its asset catalog after changing the design:

```sh
swiftc -parse-as-library scripts/generate-app-icon.swift -o /tmp/generate-cliprewind-icon
/tmp/generate-cliprewind-icon
```

## Sign, notarize, and export

Public direct distribution should use a Developer ID signature and Apple notarization. Apple’s [notarization guide](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution) and [Xcode distribution guide](https://developer.apple.com/documentation/xcode/distributing-your-app-for-beta-testing-and-releases) describe the current Organizer flow.

1. Make sure your Apple Developer account has a **Developer ID Application** certificate available in the signing keychain.
2. In Xcode, select the **ClipRewind** scheme and a Mac destination, then choose **Product → Archive**.
3. In Organizer, select the archive and choose **Distribute App → Developer ID**. Use Xcode’s notarization/upload flow, then export the notarized app locally.
4. Validate the exported app before packaging:

   ```sh
   codesign --verify --deep --strict --verbose=2 /path/to/ClipRewind.app
   spctl --assess --type execute --verbose=4 /path/to/ClipRewind.app
   xcrun stapler validate /path/to/ClipRewind.app
   ```

5. Create versioned and stable ZIP assets. The script checks the app version, arm64 architecture, signature, and stapled ticket before packaging:

   ```sh
   ./scripts/package-release.sh /path/to/ClipRewind.app 0.1.0
   ```

   It writes `dist/ClipRewind-0.1.0-macos-arm64.zip`, `dist/ClipRewind-macos-arm64.zip`, and `dist/SHA256SUMS.txt`. Upload all three files to the GitHub release. The stable ZIP keeps the README download link working for future releases.

## Publish on GitHub

After the final source and version settings are committed:

```sh
git tag -a v0.1.0 -m "ClipRewind 0.1.0"
git push origin v0.1.0
```

On GitHub, create a release for `v0.1.0`, attach the two ZIP files and `SHA256SUMS.txt`, and include concise notes. Do not treat GitHub’s automatically generated source archives as the downloadable app.

## Verify the published download

Download the ZIP through the public release page onto a second Apple Silicon Mac if available. Confirm that it extracts, opens under Gatekeeper without bypass instructions, appears in the menu bar, and completes the first-run permission flow. Test automatic and manual paste, especially images, files, and folders. Then update the README with the YouTube demo URL and the oldest macOS version that passed runtime testing.
