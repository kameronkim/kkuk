<h1><img src="Kkuk/Resources/AppIcon.png" alt="" width="64" height="64" align="absmiddle"> Kkuk</h1>

**Press down. Pack smaller.**

A macOS app for compressing a file or folder into a 7z archive. Kkuk chooses the compression method automatically.

[한국어 설명서](README.ko.md)

## Getting started

Kkuk runs on Apple Silicon Macs with macOS 26 or later. Download the ZIP from [GitHub Releases](https://github.com/kameronkim/kkuk/releases/latest), unzip it, and move `Kkuk.app` to Applications. Open it from there.

Kkuk includes 7-Zip and follows your macOS language preference for English or Korean.

1. Drop a file or folder into the window, or click to choose one.
2. Select **Compress**.
3. Check how much space you saved. Select **Result details** to see the compression settings and exact sizes before and after compression or **Show in Finder** to locate the archive.

Right-click files or folders in Finder and choose **Compress with Kkuk** to start compression immediately in a compact progress window.

## App updates

If you use 0.4.2 or earlier, follow the installation steps above to replace your copy of Kkuk. Starting with 0.5.0, you can install updates from within the app.

Kkuk checks for updates each time you open the app directly. Finder compression skips this check. Click a version number next to the Kkuk logo to read its release notes.

Select **Update** to install the new version and relaunch Kkuk. Installation is disabled while compression tasks are outstanding. You can also choose **Kkuk → Check for Updates…**.

## How it works

- Kkuk chooses compression settings based on file sizes, content samples and available memory. Documents and images can use different methods within the same 7z archive.
- For larger inputs, Kkuk can use a larger LZMA2 dictionary to find matches farther apart. Already compressed files may barely shrink.
- Before saving, Kkuk tests the archive, checks the list of files and confirms that the source has not changed.

Some extraction tools skip symbolic links that pass through another link as a security precaution.

Kkuk only creates archives. It does not extract, encrypt or split them.

## 7-Zip license

Kkuk bundles 7-Zip 26.03 by Igor Pavlov. [License texts](Kkuk/Resources/Licenses/) are included in the app. See the [engine notice](Kkuk/Resources/Licenses/NOTICE.md) for details.
