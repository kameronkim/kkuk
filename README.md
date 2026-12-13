<h1><img src="Kkuk/Resources/AppIcon.png" alt="" width="64" height="64" align="absmiddle"> Kkuk</h1>

**Press down. Pack smaller.**

A macOS app for compressing a file or folder into a 7z archive. Kkuk chooses the compression method automatically.

[한국어 설명서](README.ko.md)

## Getting started

Kkuk runs on Apple Silicon Macs with macOS 26 or later. Download the ZIP from [GitHub Releases](https://github.com/kameronkim/kkuk/releases/latest), unzip it, and move `Kkuk.app` to Applications. Open it from there.

Kkuk includes 7-Zip and follows your macOS language preference for English or Korean.

1. Drop a file or folder into the window, or click to choose one.
2. Select **Compress**.
3. Check how much space you saved. Select **Result details** to compare sizes by method or **Show in Finder** to locate the archive.

Right-click files or folders in Finder and choose **Compress with Kkuk** to start compression immediately in a compact progress window.

## App updates

If you use 0.4.2 or earlier, follow the installation steps above to replace your copy of Kkuk. Starting with 0.5.0, you can install updates from within the app.

Kkuk checks for updates each time you open the app directly. Finder compression skips this check. Click a version number next to the Kkuk logo to read its release notes.

Select **Update** to install the new version and relaunch Kkuk. Installation is disabled while compression tasks are outstanding. You can also choose **Kkuk → Check for Updates…**.

## How it works

- Depending on file types, available memory and free disk space, Kkuk compares compression settings and saves the smallest verified archive.
- When the input exceeds the default dictionary size and memory allows, Kkuk also tries the next larger dictionary to find distant matches.
- For inputs that mix text or code with other files such as images, Kkuk also tries compressing the two groups with different methods in one 7z archive.
- Comparing settings takes extra time and temporary disk space. Already compressed files may barely shrink.
- Verifies the archive and checks for source changes before finalizing it.

Compression only: extraction, encryption, and split archives are not supported.

## 7-Zip license

Kkuk bundles 7-Zip 26.03 by Igor Pavlov. [License texts](Kkuk/Resources/Licenses/) are included in the app. See the [engine notice](Kkuk/Resources/Licenses/NOTICE.md) for details.
