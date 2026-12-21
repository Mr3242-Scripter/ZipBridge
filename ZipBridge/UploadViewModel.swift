import Foundation
import Combine
import CryptoKit
import Security

struct VerificationIssue: Identifiable {
    let path: String
    let detail: String
    var id: String { path }
}

enum KeychainStore {
    private static let service = "com.mr3242.ZipBridge"
    private static let account = "github-token"

    static func readToken() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func saveToken(_ token: String) throws {
        let data = Data(token.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let update: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var insert = query
            insert[kSecValueData as String] = data
            insert[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            let addStatus = SecItemAdd(insert as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(addStatus)) }
        } else if status != errSecSuccess {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    static func deleteToken() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

@MainActor
final class UploadViewModel: ObservableObject {
    @Published var token = KeychainStore.readToken() ?? ""
    @Published var repositories: [GitHubRepository] = []
    @Published var branches: [GitHubBranch] = []
    @Published var selectedRepository: GitHubRepository?
    @Published var selectedBranch: GitHubBranch?
    @Published var archive: ExtractedArchive?
    @Published var isBusy = false
    @Published var progress = 0.0
    @Published var currentAction = "Ready"
    @Published var logs: [String] = []
    @Published var uploadedPaths = Set<String>()
    /// Live file counter including the batch currently uploading, so the
    /// displayed count moves during a batch instead of only jumping when
    /// the batch commits (which looked like a freeze at e.g. 673/2640).
    @Published var liveCompletedCount = 0
    @Published var failedPaths: [String: String] = [:]
    @Published var verificationIssues: [VerificationIssue] = []
    @Published var verifiedCount = 0
    @Published var verificationFinished = false
    /// Files that can never be uploaded (over GitHub's 100 MiB limit),
    /// path -> reason. They are excluded from upload retries and from the
    /// verification denominator so the run can actually finish instead of
    /// re-verifying forever with one permanent "missing" issue.
    @Published var skippedPaths: [String: String] = [:]
    /// Blob SHAs already proven identical this session (resume check or a
    /// previous verification), so Continue does not re-hash every file.
    private var provenSHAs: [String: String] = [:]
    @Published var archiveSizeWarning = false
    @Published var errorMessage: String?

    private var workTask: Task<Void, Never>?

    let advisoryArchiveThreshold: Int64 = 25 * 1024 * 1024
    let maximumGitHubFileSize: Int64 = 100 * 1024 * 1024
    /// Hard ceiling: batch total must stay strictly under 25,000,000 bytes (25 MB).
    let fastModeBatchLimit: Int64 = 25_000_000

    var client: GitHubClient? {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : GitHubClient(token: trimmed)
    }

    var totalFiles: Int { archive?.files.count ?? 0 }
    /// Files verification is responsible for: everything except the
    /// permanently skipped oversized ones.
    var verifiableFiles: Int {
        guard let archive else { return 0 }
        return archive.files.filter { $0.byteCount <= maximumGitHubFileSize }.count
    }
    var skippedFiles: [ArchiveFile] {
        (archive?.files ?? []).filter { skippedPaths[$0.relativePath] != nil }
    }
    var completedFiles: Int { uploadedPaths.count }
    var displayCompletedFiles: Int { max(uploadedPaths.count, liveCompletedCount) }

    func saveToken() {
        do {
            try KeychainStore.saveToken(token.trimmingCharacters(in: .whitespacesAndNewlines))
            append("GitHub token saved securely in Keychain.")
        } catch {
            errorMessage = "Could not save token: \(error.localizedDescription)"
        }
    }

    func forgetToken() {
        KeychainStore.deleteToken()
        token = ""
        repositories = []
        branches = []
        selectedRepository = nil
        selectedBranch = nil
        append("Stored token removed from this device.")
    }

    func loadRepositories() async {
        guard let client else { errorMessage = "Enter a GitHub token first."; return }
        isBusy = true
        defer { isBusy = false }
        do {
            repositories = try await client.repositories()
            append("Loaded \(repositories.count) accessible repositories.")
            if let selectedRepository, !repositories.contains(selectedRepository) {
                self.selectedRepository = nil
                selectedBranch = nil
                branches = []
            }
        } catch { errorMessage = error.localizedDescription }
    }

    func chooseRepository(_ repository: GitHubRepository) async {
        guard let client else { return }
        selectedRepository = repository
        selectedBranch = nil
        branches = []
        isBusy = true
        defer { isBusy = false }
        do {
            branches = try await client.branches(owner: ownerName, repo: repoName)
            if branches.isEmpty {
                // Empty repository: no branch exists yet. Offer the default
                // branch name; the first upload creates it.
                let fallback = GitHubBranch(name: repository.default_branch, commit: .init(sha: ""))
                branches = [fallback]
                selectedBranch = fallback
                append("\(repository.full_name) is empty; the first upload will create branch \(repository.default_branch).")
            } else {
                selectedBranch = branches.first(where: { $0.name == repository.default_branch }) ?? branches.first
                append("Loaded branches for \(repository.full_name).")
            }
        } catch { errorMessage = error.localizedDescription }
    }

    private var ownerName: String { selectedRepository?.full_name.split(separator: "/").first.map(String.init) ?? "" }
    private var repoName: String { selectedRepository?.full_name.split(separator: "/").last.map(String.init) ?? "" }

    func prepareArchive(at url: URL, protectionEnabled: Bool = true) async {
        isBusy = true
        currentAction = "Inspecting ZIP archive…"
        defer { isBusy = false }
        do {
            let extracted = try await Task.detached(priority: .userInitiated) {
                try ArchiveService.inspectAndExtract(url, protectionEnabled: protectionEnabled)
            }.value
            if let old = archive { try? FileManager.default.removeItem(at: old.extractionDirectory) }
            archive = extracted
            uploadedPaths = []
            liveCompletedCount = 0
            failedPaths = [:]
            verificationIssues = []
            verifiedCount = 0
            verificationFinished = false
            skippedPaths = [:]
            provenSHAs = [:]
            archiveSizeWarning = extracted.archiveBytes > advisoryArchiveThreshold
            progress = 0
            if archiveSizeWarning {
                append("Archive exceeds the 25 MiB advisory threshold.")
            }
            append("Inspected \(extracted.files.count) files (\(ByteCountFormatter.string(fromByteCount: extracted.archiveBytes, countStyle: .file)) compressed).")
            currentAction = "Ready to upload"
        } catch {
            errorMessage = error.localizedDescription
            currentAction = "Archive inspection failed"
        }
    }

    private func makeBatches(from files: [ArchiveFile], limitBytes: Int64) -> [[ArchiveFile]] {
        var batches: [[ArchiveFile]] = []
        var current: [ArchiveFile] = []
        var currentSize: Int64 = 0

        for file in files {
            if file.byteCount >= limitBytes {
                if !current.isEmpty {
                    batches.append(current)
                    current = []
                    currentSize = 0
                }
                batches.append([file])
                continue
            }

            if !current.isEmpty && currentSize + file.byteCount >= limitBytes {
                batches.append(current)
                current = [file]
                currentSize = file.byteCount
            } else {
                current.append(file)
                currentSize += file.byteCount
            }
        }
        if !current.isEmpty { batches.append(current) }
        return batches
    }

    func cancelUpload() {
        workTask?.cancel()
        workTask = nil
        BackgroundKeepAlive.shared.stopAll()
        isBusy = false
        currentAction = "Cancelled"
        append("Upload cancelled by user.")
    }

    func startUploadAndVerify(
        fastMode: Bool = false,
        backgroundAudio: Bool = false,
        backgroundLocation: Bool = false
    ) {
        workTask?.cancel()
        workTask = Task { [weak self] in
            await self?.uploadAndVerify(
                fastMode: fastMode,
                backgroundAudio: backgroundAudio,
                backgroundLocation: backgroundLocation
            )
        }
    }

    func uploadAndVerify(
        fastMode: Bool = false,
        backgroundAudio: Bool = false,
        backgroundLocation: Bool = false
    ) async {
        guard let archive, let client, let selectedRepository, let selectedBranch else {
            errorMessage = "Choose a ZIP, repository, branch, and valid token."
            return
        }
        isBusy = true
        verificationFinished = false
        BackgroundKeepAlive.shared.apply(
            audioEnabled: backgroundAudio,
            locationEnabled: backgroundLocation,
            uploading: true
        )
        defer {
            BackgroundKeepAlive.shared.stopAll()
            isBusy = false
            workTask = nil
        }

        let parts = selectedRepository.full_name.split(separator: "/")
        guard parts.count == 2 else { errorMessage = "Invalid repository name."; return }
        let owner = String(parts[0]), repo = String(parts[1])
        for file in archive.files where file.byteCount > maximumGitHubFileSize {
            if skippedPaths[file.relativePath] == nil {
                skippedPaths[file.relativePath] =
                    "Skipped: \(ByteCountFormatter.string(fromByteCount: file.byteCount, countStyle: .file)) exceeds GitHub's 100 MiB file limit; it cannot be uploaded."
                append("Skipped \(file.relativePath): exceeds GitHub's 100 MiB limit, will not be retried or verified.")
            }
            failedPaths.removeValue(forKey: file.relativePath)
        }
        let eligible = archive.files.filter {
            !uploadedPaths.contains($0.relativePath) && skippedPaths[$0.relativePath] == nil
        }

        if Task.isCancelled {
            currentAction = "Cancelled"
            return
        }

        if fastMode {
            append("Fast Mode on — each under-25 MB batch becomes one Git commit (parallel blobs).")
            await uploadFast(eligible, client: client, owner: owner, repo: repo, branch: selectedBranch.name)
        } else {
            await uploadSequential(eligible, client: client, owner: owner, repo: repo, branch: selectedBranch.name)
        }

        if Task.isCancelled {
            currentAction = "Cancelled"
            append("Upload cancelled by user.")
            return
        }

        await verifyArchive(
            archive,
            client: client,
            owner: owner,
            repo: repo,
            branch: selectedBranch.name,
            fastMode: fastMode
        )
    }

    private func uploadSequential(
        _ eligible: [ArchiveFile],
        client: GitHubClient,
        owner: String,
        repo: String,
        branch: String
    ) async {
        // One tree fetch up front: tells us which files already exist (and
        // their blob SHAs) instead of a Contents GET before every upload.
        // A failed fetch (e.g. empty repository) means "nothing exists yet".
        var knownSHAs: [String: String] = [:]
        var treeKnown = false
        if let tree = try? await client.remoteTree(owner: owner, repo: repo, branch: branch), !tree.truncated {
            treeKnown = true
            for item in tree.tree where item.type == "blob" {
                if let sha = item.sha { knownSHAs[item.path] = sha }
            }
        }
        var finishedThisRun = 0
        for file in eligible {
            if Task.isCancelled { return }
            currentAction = "Uploading \(file.relativePath)"
            if file.byteCount > maximumGitHubFileSize {
                failedPaths[file.relativePath] = "Exceeds GitHub's 100 MiB Contents API file limit."
                append("Skipped \(file.relativePath): file exceeds 100 MiB.")
                finishedThisRun += 1
                progress = Double(finishedThisRun) / Double(max(eligible.count, 1))
                continue
            }
            do {
                try await uploadOne(
                    file, client: client, owner: owner, repo: repo, branch: branch,
                    knownExistingSHA: treeKnown ? .some(knownSHAs[file.relativePath]) : nil
                )
                uploadedPaths.insert(file.relativePath)
                liveCompletedCount = uploadedPaths.count
                failedPaths.removeValue(forKey: file.relativePath)
                append("Uploaded \(file.relativePath) — committed.")
            } catch {
                failedPaths[file.relativePath] = error.localizedDescription
                append("Upload failed for \(file.relativePath): \(error.localizedDescription)")
                currentAction = "Paused after upload failure"
                break
            }
            finishedThisRun += 1
            progress = Double(finishedThisRun) / Double(max(eligible.count, 1))
        }
    }

    private func uploadFast(
        _ eligible: [ArchiveFile],
        client: GitHubClient,
        owner: String,
        repo: String,
        branch: String
    ) async {
        let total = max(eligible.count, 1)
        var finishedThisRun = 0
        var pending = eligible

        // Resume support: one tree fetch tells us what is already in the
        // repository; files whose Git blob SHA already matches are skipped
        // instead of being re-uploaded after an interruption.
        if let tree = try? await client.remoteTree(owner: owner, repo: repo, branch: branch),
           !tree.truncated {
            var remoteSHAs: [String: String] = [:]
            for item in tree.tree where item.type == "blob" {
                if let sha = item.sha { remoteSHAs[item.path] = sha }
            }
            if !remoteSHAs.isEmpty {
                currentAction = "Checking already-uploaded files…"
                let candidates = eligible.filter { remoteSHAs[$0.relativePath] != nil }
                let proven = await Task.detached(priority: .userInitiated) {
                    Self.identicalSHAs(candidates, remoteSHAs: remoteSHAs)
                }.value
                let already = Set(proven.keys)
                if !already.isEmpty {
                    provenSHAs.merge(proven) { _, new in new }
                    uploadedPaths.formUnion(already)
                    liveCompletedCount = uploadedPaths.count
                    var updatedFailures = failedPaths
                    for path in already { updatedFailures.removeValue(forKey: path) }
                    failedPaths = updatedFailures
                    finishedThisRun += already.count
                    progress = Double(finishedThisRun) / Double(total)
                    append("Resume: skipped \(already.count) file(s) already identical in the repository.")
                    pending = eligible.filter { !already.contains($0.relativePath) }
                }
            }
        }

        let batches = makeBatches(from: pending, limitBytes: fastModeBatchLimit)

        for (batchIndex, batch) in batches.enumerated() {
            if Task.isCancelled { return }
            let batchBytes = batch.reduce(Int64(0)) { $0 + $1.byteCount }
            currentAction = "Fast upload batch \(batchIndex + 1)/\(batches.count) (\(batch.count) files, \(ByteCountFormatter.string(fromByteCount: batchBytes, countStyle: .file)))"

            var workable: [ArchiveFile] = []
            var updatedFailures = failedPaths
            for file in batch {
                if file.byteCount > maximumGitHubFileSize {
                    updatedFailures[file.relativePath] = "Exceeds GitHub's 100 MiB file limit."
                    append("Skipped \(file.relativePath): file exceeds 100 MiB.")
                    finishedThisRun += 1
                } else {
                    workable.append(file)
                }
            }
            failedPaths = updatedFailures
            progress = Double(finishedThisRun) / Double(total)
            guard !workable.isEmpty else { continue }

            let finishedBeforeBatch = finishedThisRun
            let uploadedBeforeBatch = uploadedPaths.count
            let workableCount = workable.count
            let batchNumber = batchIndex + 1
            let batchTotal = batches.count
            do {
                try await client.uploadBatch(
                    files: workable.map { (path: $0.relativePath, localURL: $0.localURL, byteCount: $0.byteCount) },
                    owner: owner,
                    repo: repo,
                    branch: branch,
                    message: "ZipBridge fast batch \(batchNumber)/\(batchTotal) (\(workableCount) files)",
                    progress: { [weak self] completedBlobs, totalBlobs, inlineFiles in
                        guard completedBlobs == totalBlobs || completedBlobs % 10 == 0 else { return }
                        Task { @MainActor in
                            guard let self, !Task.isCancelled else { return }
                            let inlineNote = inlineFiles > 0 ? " + \(inlineFiles) inline" : ""
                            self.currentAction = "Fast upload batch \(batchNumber)/\(batchTotal) — blobs \(completedBlobs)/\(totalBlobs)\(inlineNote)"
                            let batchFraction = totalBlobs == 0 ? 1.0 : Double(completedBlobs) / Double(totalBlobs)
                            self.progress = (Double(finishedBeforeBatch) + Double(workableCount) * batchFraction) / Double(total)
                            self.liveCompletedCount = max(self.uploadedPaths.count, uploadedBeforeBatch + Int(Double(workableCount) * batchFraction))
                        }
                    },
                    status: { [weak self] message in
                        Task { @MainActor in
                            guard let self, !Task.isCancelled else { return }
                            self.currentAction = "Batch \(batchNumber)/\(batchTotal) — \(message)"
                        }
                    }
                )

                uploadedPaths.formUnion(workable.map(\.relativePath))
                liveCompletedCount = uploadedPaths.count
                var clearedFailures = failedPaths
                for file in workable { clearedFailures.removeValue(forKey: file.relativePath) }
                failedPaths = clearedFailures
                finishedThisRun += workableCount
                progress = Double(finishedThisRun) / Double(total)
                append("Uploaded batch \(batchNumber)/\(batchTotal) (\(workableCount) files) — commit.")
            } catch {
                if Task.isCancelled { return }
                var failures = failedPaths
                for file in workable {
                    failures[file.relativePath] = error.localizedDescription
                }
                failedPaths = failures
                liveCompletedCount = uploadedPaths.count
                finishedThisRun += workableCount
                progress = Double(finishedThisRun) / Double(total)
                append("Upload failed for batch \(batchNumber)/\(batchTotal): \(error.localizedDescription)")
                currentAction = "Paused after upload failure"
                break
            }
        }
    }

    /// Paths whose local Git blob SHA already matches the remote tree.
    /// Runs off the main actor (called via Task.detached).
    nonisolated static func identicalSHAs(
        _ files: [ArchiveFile],
        remoteSHAs: [String: String]
    ) -> [String: String] {
        var identical: [String: String] = [:]
        for file in files {
            guard let remoteSHA = remoteSHAs[file.relativePath],
                  let data = try? Data(contentsOf: file.localURL, options: .mappedIfSafe),
                  Int64(data.count) == file.byteCount else { continue }
            var hasher = Insecure.SHA1()
            hasher.update(data: Data("blob \(data.count)\0".utf8))
            hasher.update(data: data)
            let localSHA = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            if localSHA == remoteSHA { identical[file.relativePath] = remoteSHA }
        }
        return identical
    }

    private func uploadOne(
        _ file: ArchiveFile,
        client: GitHubClient,
        owner: String,
        repo: String,
        branch: String,
        knownExistingSHA: String?? = nil
    ) async throws {
        let data = try Data(contentsOf: file.localURL, options: .mappedIfSafe)
        guard Int64(data.count) == file.byteCount else {
            throw NSError(
                domain: "ZipBridge",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Local extracted file size changed unexpectedly."]
            )
        }
        try await client.upload(
            data: data,
            owner: owner,
            repo: repo,
            path: file.relativePath,
            branch: branch,
            message: "Upload \(file.relativePath) via ZipBridge",
            knownExistingSHA: knownExistingSHA,
            status: { [weak self] message in
                Task { @MainActor in self?.currentAction = message }
            }
        )
    }

    func retryFailedUploads(
        fastMode: Bool = false,
        backgroundAudio: Bool = false,
        backgroundLocation: Bool = false
    ) {
        failedPaths = failedPaths.filter { $0.value.contains("100 MiB") }
        startUploadAndVerify(
            fastMode: fastMode,
            backgroundAudio: backgroundAudio,
            backgroundLocation: backgroundLocation
        )
    }

    private func verifyArchive(
        _ archive: ExtractedArchive,
        client: GitHubClient,
        owner: String,
        repo: String,
        branch: String,
        fastMode: Bool
    ) async {
        currentAction = "Checking remote repository…"
        verificationIssues = []
        verifiedCount = 0
        do {
            let tree = try await client.remoteTree(owner: owner, repo: repo, branch: branch)
            guard !tree.truncated else {
                throw NSError(
                    domain: "ZipBridge",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "GitHub truncated the repository tree. Full verification cannot be guaranteed."]
                )
            }
            let remote = Dictionary(
                uniqueKeysWithValues: tree.tree.filter { $0.type == "blob" }.map { ($0.path, (size: $0.size ?? -1, sha: $0.sha)) }
            )

            let toVerify = archive.files.filter { skippedPaths[$0.relativePath] == nil }
            if fastMode {
                await verifyFast(toVerify, remote: remote, client: client, owner: owner, repo: repo, branch: branch)
            } else {
                await verifySequential(toVerify, remote: remote, client: client, owner: owner, repo: repo, branch: branch)
            }

            if Task.isCancelled { return }

            if verificationIssues.isEmpty {
                for file in toVerify {
                    if let sha = remote[file.relativePath]?.sha { provenSHAs[file.relativePath] = sha }
                }
            }
            verificationFinished = true
            progress = 1
            let skippedNote = skippedPaths.isEmpty
                ? ""
                : ", \(skippedPaths.count) skipped over 100 MiB (\(skippedPaths.keys.sorted().joined(separator: ", ")))"
            if verificationIssues.isEmpty && verifiedCount == toVerify.count {
                currentAction = skippedPaths.isEmpty
                    ? "All files verified — done"
                    : "Done — everything uploadable is verified"
                append("Finished: \(verifiedCount)/\(toVerify.count) files verified (Git blob SHA)\(skippedNote). Nothing left to upload or verify.")
            } else {
                currentAction = "Verification needs attention"
                append("Verification completed with \(verificationIssues.count) issue(s); \(verifiedCount)/\(toVerify.count) files match\(skippedNote).")
                for issue in verificationIssues {
                    append("Remaining: \(issue.path) — \(issue.detail)")
                }
            }
        } catch {
            if Task.isCancelled { return }
            verificationFinished = false
            currentAction = "Verification failed"
            errorMessage = error.localizedDescription
            append("Verification could not be completed: \(error.localizedDescription)")
        }
    }

    private func verifySequential(
        _ files: [ArchiveFile],
        remote: [String: (size: Int, sha: String?)],
        client: GitHubClient,
        owner: String,
        repo: String,
        branch: String
    ) async {
        var pendingVerified = 0
        for (index, file) in files.enumerated() {
            if Task.isCancelled { return }
            if index % 25 == 0 {
                currentAction = "Verifying \(index)/\(files.count) — \(file.relativePath)"
            }
            if let issue = await verifyOne(file, remote: remote, proven: provenSHAs, client: client, owner: owner, repo: repo, branch: branch) {
                verificationIssues.append(issue)
            } else {
                pendingVerified += 1
            }
            if index % 25 == 24 || index == files.count - 1 {
                verifiedCount += pendingVerified
                pendingVerified = 0
            }
        }
    }

    private func verifyFast(
        _ files: [ArchiveFile],
        remote: [String: (size: Int, sha: String?)],
        client: GitHubClient,
        owner: String,
        repo: String,
        branch: String
    ) async {
        let batches = makeBatches(from: files, limitBytes: fastModeBatchLimit)

        for (batchIndex, batch) in batches.enumerated() {
            if Task.isCancelled { return }
            let batchBytes = batch.reduce(Int64(0)) { $0 + $1.byteCount }
            currentAction = "Fast verify batch \(batchIndex + 1)/\(batches.count) (\(batch.count) files, \(ByteCountFormatter.string(fromByteCount: batchBytes, countStyle: .file)))"

            // Sliding window of 4; hashing runs off the main actor.
            var batchVerified = 0
            var nextIndex = 0
            let proven = provenSHAs
            await withTaskGroup(of: VerificationIssue?.self) { group in
                while nextIndex < min(4, batch.count) {
                    let file = batch[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        await self.verifyOne(file, remote: remote, proven: proven, client: client, owner: owner, repo: repo, branch: branch)
                    }
                }
                for await issue in group {
                    if let issue {
                        verificationIssues.append(issue)
                    } else {
                        batchVerified += 1
                    }
                    if nextIndex < batch.count {
                        let file = batch[nextIndex]
                        nextIndex += 1
                        group.addTask {
                            await self.verifyOne(file, remote: remote, proven: proven, client: client, owner: owner, repo: repo, branch: branch)
                        }
                    }
                }
            }
            verifiedCount += batchVerified
            currentAction = "Verifying — \(verifiedCount)/\(files.count) files match so far"
        }
    }

    private nonisolated func verifyOne(
        _ file: ArchiveFile,
        remote: [String: (size: Int, sha: String?)],
        proven: [String: String] = [:],
        client: GitHubClient,
        owner: String,
        repo: String,
        branch: String
    ) async -> VerificationIssue? {
        guard let remoteEntry = remote[file.relativePath] else {
            return VerificationIssue(path: file.relativePath, detail: "Missing from destination repository.")
        }
        if let provenSHA = proven[file.relativePath], provenSHA == remoteEntry.sha {
            return nil
        }
        guard Int64(remoteEntry.size) == file.byteCount else {
            return VerificationIssue(
                path: file.relativePath,
                detail: "Size mismatch: expected \(file.byteCount), found \(remoteEntry.size)."
            )
        }
        do {
            // Git blob identity: SHA-1 of "blob <size>\0" + contents. The
            // tree already carries the remote blob SHA, so verification is
            // exact without re-downloading every uploaded file.
            let localData = try Data(contentsOf: file.localURL, options: .mappedIfSafe)
            var hasher = Insecure.SHA1()
            hasher.update(data: Data("blob \(localData.count)\0".utf8))
            hasher.update(data: localData)
            let localBlobSHA = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            if let remoteSHA = remoteEntry.sha, remoteSHA == localBlobSHA {
                return nil
            }
            if remoteEntry.sha == nil {
                // Tree carried no SHA (unexpected): fall back to size only.
                return nil
            }
            return VerificationIssue(path: file.relativePath, detail: "Content mismatch (Git blob SHA differs).")
        } catch {
            return VerificationIssue(
                path: file.relativePath,
                detail: "Could not read local file: \(error.localizedDescription)"
            )
        }
    }

    func append(_ message: String) {
        logs.append(message)
        if logs.count > 150 { logs.removeFirst(logs.count - 150) }
    }
}
