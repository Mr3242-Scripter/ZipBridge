# ZipBridge

ZipBridge is a native SwiftUI iOS app (minimum iOS 16) for importing ZIP archives and uploading their extracted files to a selected GitHub repository.

## Features
- Import ZIP archives (and IPA files, which are ZIP containers) through the iOS Files picker.
- Enter a classic or fine-grained GitHub Personal Access Token; store it in iOS Keychain.
- Load repositories accessible to the token, then choose a repository and branch.
- Inspect and extract ZIP files while rejecting absolute paths, traversal paths, symlinks, duplicate paths, and unsupported entries.
- 25 MiB archive-size threshold is advisory. If exceeded, extraction continues and each file is checked independently.
- Upload regular files sequentially, one GitHub Contents API commit per file, preserving paths. Fast Mode (Settings) instead packs files into under-25 MB batches, one Git commit per batch.
- Upload into a brand-new empty repository: the first upload creates the default branch.
- Update existing destination files by retrieving and supplying their current blob SHA.
- Skip and report individual files above GitHub's 100 MiB Contents API limit.
- Fetch the remote recursive Git tree after upload; compare every expected path, byte count, and Git blob SHA against the local files (no re-download needed).
- Report missing, mismatched, unreadable, or skipped files. The UI reports success only when every ZIP file is present and byte-for-byte verified.

## Build
Open `ZipBridge.xcodeproj` in Xcode 15 or later, select a development team under Signing & Capabilities, and build for iOS 16+. ZIPFoundation is resolved through Swift Package Manager.

## GitHub token permissions
Use a token with repository access and **Contents: Read and write** permission. Fine-grained tokens also need Metadata read access. The token is stored locally in Keychain; it is not embedded in the app or written to logs.

## Upload details
The archive-size threshold does not reject a ZIP. By default files are uploaded one at a time; the next upload starts only after GitHub confirms the previous request, and every successful file upload creates its own commit. In Fast Mode, files are packed into batches that stay under 25 MB and each batch becomes a single commit via the Git Data API. Identical contents share one blob upload, small text files are inlined into the tree request, remaining blobs upload with bounded concurrency and paced starts (GitHub secondary rate limits), progress is shown per blob, and files already identical in the repository are skipped on resume. Uploads retry with backoff on conflicts and on GitHub secondary rate limits (403/429), honoring Retry-After. GitHub's Contents API has a 100 MiB per-file limit, and repository branch protection or token permissions may prevent writes.

## Manually triggered unsigned IPA releases

The GitHub Actions workflow at `.github/workflows/nightly-ipa-release.yml` runs **only when you manually start it** from **Actions → Nightly IPA Release → Run workflow**. It has no scheduled trigger.

It builds the app for physical iOS devices without an Apple signing certificate or provisioning profile, packages the app as an unsigned IPA, calculates its SHA-256 checksum, and uploads both files to a GitHub prerelease.

### Release detection and uploads

- The workflow uses one release tag per UTC day: `nightly-YYYYMMDD`.
- When manually run, it checks whether that day's release already exists.
- If it does not exist, the workflow creates a new prerelease.
- If it already exists, the workflow reuses it and replaces the previous IPA/checksum assets.
- The release contains `ZipBridge-unsigned-<build number>.ipa` and `SHA256SUMS.txt`.

No Apple Developer account, certificate, provisioning profile, or signing secrets are required. The workflow uses the repository's built-in GitHub Actions token to create and upload release assets.

**Installation note:** the IPA is intentionally unsigned. It is suitable for sharing as a build artifact, but it cannot be installed directly on a standard iPhone as-is. It must be signed with a suitable certificate and provisioning profile before installation. An unsigned build is not an App Store-distributable IPA.
