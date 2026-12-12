<h1><img src="Kkuk/Resources/AppIcon.png" alt="" width="64" height="64" align="absmiddle"> Kkuk</h1>

**Press down. Pack smaller.**

A macOS app for compressing a file or folder into a 7z archive. Kkuk chooses the compression method automatically.

[한국어 설명서](README.ko.md)

## Getting started

Open `Kkuk.app` on an Apple Silicon Mac running macOS 26 or later. No separate 7-Zip installation is needed. The app supports English and Korean, following your macOS language preference.

1. Drop a file or folder into the window, or click to choose one.
2. Select **Compress**.
3. Check how much space you saved. Select **Result details** to compare sizes by method or **Show in Finder** to locate the archive.

Right-click files or folders in Finder and choose **Compress with Kkuk** to start compression immediately in a compact progress window.

## App updates

Click a version number next to the Kkuk logo to read its release notes. Update-enabled builds check for a new version each time you open the app directly. Finder compression skips this check.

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
