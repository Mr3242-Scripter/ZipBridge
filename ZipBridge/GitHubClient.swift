import Foundation
import CryptoKit

struct GitHubRepository: Decodable, Identifiable, Hashable {
    let id: Int
    let full_name: String
    let default_branch: String
    let isPrivate: Bool

    enum CodingKeys: String, CodingKey {
        case id, full_name, default_branch
        case isPrivate = "private"
    }
}

struct GitHubBranch: Decodable, Identifiable, Hashable {
    struct Commit: Decodable, Hashable { let sha: String }
    let name: String
    let commit: Commit
    var id: String { name }
}

struct GitHubContent: Decodable { let sha: String? }

struct GitTreeResponse: Decodable {
    struct Item: Decodable {
        let path: String
        let type: String
        let size: Int?
        let sha: String?
    }
    let tree: [Item]
    let truncated: Bool
}

enum GitHubClientError: LocalizedError {
    case invalidResponse
    case http(Int, String, TimeInterval?)
    case invalidRepository
    case timedOut

    var errorDescription: String? {
        switch self {
        case .invalidResponse: return "GitHub returned an invalid response."
        case .http(let code, let message, _): return "GitHub API error (\(code)): \(message)"
        case .invalidRepository: return "Choose a valid owner/repository destination."
        case .timedOut: return "The request timed out. Try again, or use smaller batches."
        }
    }
}

final class GitHubClient {
    typealias StatusHandler = @Sendable (String) -> Void

    private let token: String
    private let base = URL(string: "https://api.github.com")!
    private let decoder = JSONDecoder()
    private let session: URLSession
    // Blob POSTs are content-creating requests. GitHub's secondary rate
    // limits allow at most ~80 content-creating requests per minute (and
    // ~500 per hour); pacing starts at 0.34 s (~176/minute) tripped that
    // limit after the first large batch, and the following batch then sat
    // in invisible 403 retry backoff with a frozen file counter. Pace
    // starts at 0.8 s (75/minute) to stay under the limit; transfers
    // still overlap (up to 6 concurrent), so bandwidth is not wasted.
    // When GitHub still rate-limits (e.g. the hourly cap), a shared gate
    // holds every uploader until Retry-After expires and the wait is
    // reported through the status handler instead of looking stuck.
    private let blobPaceLock = NSLock()
    private var nextBlobStart = Date.distantPast
    private var rateLimitedUntil = Date.distantPast

    init(token: String) {
        self.token = token
        let config = URLSessionConfiguration.default
        // Idle timeout: a connection that transfers nothing for 45 s is
        // dead, fail it instead of hanging. The per-request watchdog in
        // request(...) caps total duration on top of this.
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 900
        // Never park a request waiting for connectivity to return: that
        // looks exactly like a frozen upload. Fail fast and let the
        // retry logic report what is happening.
        config.waitsForConnectivity = false
        config.httpMaximumConnectionsPerHost = 6
        self.session = URLSession(configuration: config)
    }

    /// Runs one request with a total-duration watchdog. A request that
    /// exceeds `timeout` is cancelled and reported as `.timedOut`, so no
    /// single call can freeze an upload indefinitely.
    private func request(
        path: String,
        method: String = "GET",
        body: Data? = nil,
        timeout: TimeInterval = 90
    ) async throws -> Data {
        try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                try await self.performRequest(path: path, method: method, body: body)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                throw GitHubClientError.timedOut
            }
            guard let result = try await group.next() else {
                throw GitHubClientError.invalidResponse
            }
            group.cancelAll()
            return result
        }
    }

    private func performRequest(path: String, method: String, body: Data?) async throws -> Data {
        guard let url = URL(string: path, relativeTo: base) else { throw GitHubClientError.invalidResponse }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        // Idle timeout (no bytes moving), not a total cap: slow but
        // progressing uploads survive, stalled ones fail within 45 s.
        request.timeoutInterval = 45
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("ZipBridge-iOS", forHTTPHeaderField: "User-Agent")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw GitHubClientError.invalidResponse }
            if !(200...299).contains(http.statusCode) {
                let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                var message = payload?["message"] as? String ?? "Request failed."
                if let errors = payload?["errors"] as? [[String: Any]] {
                    let details = errors.compactMap { $0["message"] as? String }
                    if !details.isEmpty { message += " " + details.joined(separator: "; ") }
                }
                let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
                throw GitHubClientError.http(http.statusCode, message, retryAfter)
            }
            return data
        } catch let urlError as URLError where urlError.code == .timedOut {
            throw GitHubClientError.timedOut
        }
    }

    private func pathComponent(_ value: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private func queryValue(_ value: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=?#")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private func encodedPath(_ path: String) -> String {
        path.split(separator: "/").map { pathComponent(String($0)) }.joined(separator: "/")
    }

    /// True only for genuine rate limiting. A plain 403 (bad token, no
    /// permission) must fail immediately, not retry for an hour.
    private func isRateLimit(code: Int, message: String, retryAfter: TimeInterval?) -> Bool {
        if code == 429 { return true }
        guard code == 403 else { return false }
        if retryAfter != nil { return true }
        let lowered = message.lowercased()
        return lowered.contains("rate limit") || lowered.contains("abuse")
    }

    /// Records a rate-limit response in the shared gate and returns how
    /// long GitHub asked us to wait. Retry-After is honoured in full:
    /// retrying early only extends the limit and looks like a stall.
    @discardableResult
    private func noteRateLimit(retryAfter: TimeInterval?, attempt: Int) -> TimeInterval {
        let delay = retryAfter ?? min(Double(attempt) * 15, 120)
        let until = Date().addingTimeInterval(max(delay, 1))
        blobPaceLock.lock()
        if until > rateLimitedUntil { rateLimitedUntil = until }
        blobPaceLock.unlock()
        return max(delay, 1)
    }

    /// Waits out the shared rate-limit gate, reporting a countdown so the
    /// user sees exactly why nothing is moving and for how long.
    private func waitForRateLimitGate(status: StatusHandler?) async throws {
        while true {
            blobPaceLock.lock()
            let gate = rateLimitedUntil
            blobPaceLock.unlock()
            let remaining = gate.timeIntervalSinceNow
            if remaining <= 0 { return }
            status?("GitHub rate limit — waiting \(Int(ceil(remaining)))s, upload resumes automatically, keep the app open…")
            let chunk = remaining > 120 ? 5.0 : min(remaining, 1.0)
            try await Task.sleep(nanoseconds: UInt64(chunk * 1_000_000_000))
        }
    }

    private func waitForBlobSlot(status: StatusHandler?) async throws {
        try await waitForRateLimitGate(status: status)
        blobPaceLock.lock()
        let start = max(Date(), nextBlobStart)
        nextBlobStart = start.addingTimeInterval(0.8)
        blobPaceLock.unlock()
        let wait = start.timeIntervalSinceNow
        if wait > 0 {
            try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
        }
    }

    /// Request with visible retries: rate limits wait out the shared gate
    /// (up to ~20 rounds, enough for the hourly content cap), transient
    /// 5xx/timeouts retry a few times. Used for the batch-transition
    /// calls (tree/commit/ref) which previously had no retry at all and
    /// could hang or fail silently right after a batch committed.
    private func requestRetrying(
        path: String,
        method: String = "GET",
        body: Data? = nil,
        timeout: TimeInterval = 90,
        label: String,
        status: StatusHandler?
    ) async throws -> Data {
        var rateLimitRounds = 0
        var transientRounds = 0
        while true {
            do {
                return try await request(path: path, method: method, body: body, timeout: timeout)
            } catch GitHubClientError.http(let code, let message, let retryAfter)
                where isRateLimit(code: code, message: message, retryAfter: retryAfter) {
                rateLimitRounds += 1
                if rateLimitRounds > 20 { throw GitHubClientError.http(code, message, retryAfter) }
                let delay = noteRateLimit(retryAfter: retryAfter, attempt: rateLimitRounds)
                status?("GitHub rate limit while \(label) — waiting \(Int(ceil(delay)))s before retry \(rateLimitRounds)…")
                try await waitForRateLimitGate(status: status)
            } catch GitHubClientError.timedOut {
                transientRounds += 1
                if transientRounds >= 4 { throw GitHubClientError.timedOut }
                status?("Timed out while \(label) — retrying (\(transientRounds)/3)…")
                try await Task.sleep(nanoseconds: UInt64(transientRounds) * 1_000_000_000)
            } catch GitHubClientError.http(let code, let message, let retryAfter)
                where code == 502 || code == 503 || code == 504 {
                transientRounds += 1
                if transientRounds >= 4 { throw GitHubClientError.http(code, message, retryAfter) }
                status?("GitHub error \(code) while \(label) — retrying (\(transientRounds)/3)…")
                try await Task.sleep(nanoseconds: UInt64(transientRounds) * 1_000_000_000)
            }
        }
    }

    func repositories() async throws -> [GitHubRepository] {
        var result: [GitHubRepository] = []
        var page = 1
        while true {
            let data = try await request(path: "/user/repos?per_page=100&sort=updated&affiliation=owner,collaborator,organization_member&page=\(page)")
            let batch = try decoder.decode([GitHubRepository].self, from: data)
            result.append(contentsOf: batch)
            if batch.count < 100 { return result }
            page += 1
        }
    }

    func branches(owner: String, repo: String) async throws -> [GitHubBranch] {
        var result: [GitHubBranch] = []
        var page = 1
        while true {
            let data = try await request(path: "/repos/\(pathComponent(owner))/\(pathComponent(repo))/branches?per_page=100&page=\(page)")
            let batch = try decoder.decode([GitHubBranch].self, from: data)
            result.append(contentsOf: batch)
            if batch.count < 100 { return result }
            page += 1
        }
    }

    func existingSHA(owner: String, repo: String, path: String, branch: String) async throws -> String? {
        let ref = queryValue(branch)
        let route = "/repos/\(pathComponent(owner))/\(pathComponent(repo))/contents/\(encodedPath(path))?ref=\(ref)"
        do {
            let data = try await request(path: route)
            return try decoder.decode(GitHubContent.self, from: data).sha
        } catch GitHubClientError.http(let code, _, _) where code == 404 {
            return nil
        }
    }

    /// Single-file upload via Contents API, with visible retries on
    /// conflict / timeout / rate limit.
    func upload(data: Data, owner: String, repo: String, path: String, branch: String, message: String, knownExistingSHA: String?? = nil, status: StatusHandler? = nil) async throws {
        var transientRounds = 0
        var rateLimitRounds = 0
        var firstAttempt = true
        // Total-duration watchdog scaled to payload size (base64 inflates
        // by ~37%): generous for slow uplinks, but never infinite.
        let timeout = min(600, max(90, 30 + Double(data.count) / 150_000))
        while true {
            do {
                let sha: String?
                if firstAttempt, let knownExistingSHA {
                    sha = knownExistingSHA
                } else {
                    sha = try await existingSHA(owner: owner, repo: repo, path: path, branch: branch)
                }
                firstAttempt = false
                var payload: [String: Any] = [
                    "message": message,
                    "content": data.base64EncodedString(),
                    "branch": branch
                ]
                if let sha { payload["sha"] = sha }
                let body = try JSONSerialization.data(withJSONObject: payload)
                let route = "/repos/\(pathComponent(owner))/\(pathComponent(repo))/contents/\(encodedPath(path))"
                _ = try await request(path: route, method: "PUT", body: body, timeout: timeout)
                return
            } catch GitHubClientError.http(let code, let message, let retryAfter)
                where isRateLimit(code: code, message: message, retryAfter: retryAfter) {
                rateLimitRounds += 1
                if rateLimitRounds > 20 { throw GitHubClientError.http(code, message, retryAfter) }
                let delay = noteRateLimit(retryAfter: retryAfter, attempt: rateLimitRounds)
                status?("GitHub rate limit — waiting \(Int(ceil(delay)))s before retry \(rateLimitRounds)…")
                try await waitForRateLimitGate(status: status)
            } catch GitHubClientError.http(let code, let message, let retryAfter)
                where code == 409 || code == 400 || code == 422 || code == 502 || code == 503 || code == 504 {
                transientRounds += 1
                if transientRounds >= 5 { throw GitHubClientError.http(code, message, retryAfter) }
                status?("GitHub error \(code) — retrying (\(transientRounds)/4)…")
                try await Task.sleep(nanoseconds: UInt64(transientRounds) * 500_000_000)
            } catch GitHubClientError.timedOut {
                transientRounds += 1
                if transientRounds >= 5 { throw GitHubClientError.timedOut }
                status?("Upload timed out — retrying (\(transientRounds)/4)…")
                try await Task.sleep(nanoseconds: UInt64(transientRounds) * 500_000_000)
            }
        }
    }

    // MARK: - Git Data API (true multi-file commit for Fast Mode)

    private struct BlobResponse: Decodable { let sha: String }
    private struct TreeResponse: Decodable { let sha: String }
    private struct CommitResponse: Decodable { let sha: String }
    private struct RefResponse: Decodable {
        struct Object: Decodable { let sha: String }
        let object: Object
    }

    /// Creates one commit containing all provided files.
    ///
    /// Speed notes: file data is read and hashed once here (off the main
    /// actor), identical contents share a single blob upload, small text
    /// files are inlined directly into the tree request (no blob request
    /// at all), and remaining blobs upload through a sliding window of 6
    /// concurrent requests, largest first, with paced starts so GitHub's
    /// secondary rate limit is not tripped. Progress is reported after
    /// every blob so a large batch never looks stuck.
    func uploadBatch(
        files: [(path: String, localURL: URL, byteCount: Int64)],
        owner: String,
        repo: String,
        branch: String,
        message: String,
        progress: (@Sendable (_ completedBlobs: Int, _ totalBlobs: Int, _ inlineFiles: Int) -> Void)? = nil,
        status: StatusHandler? = nil
    ) async throws {
        guard !files.isEmpty else { return }

        let o = pathComponent(owner)
        let r = pathComponent(repo)
        let refName = encodedPath(branch)

        // Heartbeat: if no blob completes for 15 s (large file, slow
        // uplink, rate-limit wait), say so instead of looking frozen.
        let progressBox = BatchProgressBox()
        let heartbeat = Task {
            var lastCompleted = -1
            var quietSeconds = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if Task.isCancelled { break }
                let snapshot = progressBox.snapshot()
                if snapshot.completed == lastCompleted {
                    quietSeconds += 5
                    if quietSeconds >= 15 {
                        status?("Still working — \(snapshot.phase), blobs \(snapshot.completed)/\(snapshot.total), no new blob for \(quietSeconds)s (large file or GitHub wait)…")
                    }
                } else {
                    lastCompleted = snapshot.completed
                    quietSeconds = 0
                }
            }
        }
        defer { heartbeat.cancel() }

        // 1. Current branch tip (nil for an empty repository with no commits yet)
        status?("Checking branch…")
        progressBox.setPhase("checking branch")
        let headSHA: String?
        do {
            let refData = try await requestRetrying(path: "/repos/\(o)/\(r)/git/ref/heads/\(refName)", label: "checking the branch", status: status)
            headSHA = try decoder.decode(RefResponse.self, from: refData).object.sha
        } catch GitHubClientError.http(let code, _, _) where code == 404 || code == 409 {
            headSHA = nil
        }

        // 2. Read + hash each file once; dedupe identical contents and
        // inline small text files into the tree (capped so the tree
        // request itself stays a reasonable size).
        var uniqueDataByLocalSHA: [String: Data] = [:]
        var localSHAByPath: [String: String] = [:]
        var inlineContentByPath: [String: String] = [:]
        var inlineBytes = 0
        status?("Reading and hashing \(files.count) files…")
        progressBox.setPhase("reading and hashing files")
        for file in files {
            if Task.isCancelled { throw CancellationError() }
            let data = try Data(contentsOf: file.localURL, options: .mappedIfSafe)
            guard Int64(data.count) == file.byteCount else {
                throw NSError(
                    domain: "ZipBridge",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Local extracted file size changed for \(file.path)."]
                )
            }
            var hasher = Insecure.SHA1()
            hasher.update(data: Data("blob \(data.count)\0".utf8))
            hasher.update(data: data)
            let localSHA = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            localSHAByPath[file.path] = localSHA
            if data.count <= 512 * 1024,
               inlineBytes + data.count <= 4 * 1024 * 1024,
               !data.contains(0),
               let text = String(bytes: data, encoding: .utf8) {
                inlineContentByPath[file.path] = text
                inlineBytes += data.count
            } else if uniqueDataByLocalSHA[localSHA] == nil {
                uniqueDataByLocalSHA[localSHA] = data
            }
        }

        // 3. Upload unique blobs: sliding window (no slice barriers, so a
        // slow large blob never idles the other slots), largest first.
        let uniqueBlobs = uniqueDataByLocalSHA
            .map { (localSHA: $0.key, data: $0.value) }
            .sorted { $0.data.count > $1.data.count }
        var remoteSHAByLocalSHA: [String: String] = [:]
        progressBox.setTotal(uniqueBlobs.count)
        progressBox.setPhase("uploading blobs")
        status?("Uploading \(uniqueBlobs.count) blobs + \(inlineContentByPath.count) inline files…")
        progress?(0, uniqueBlobs.count, inlineContentByPath.count)
        if !uniqueBlobs.isEmpty {
            let maxConcurrent = 6
            var nextIndex = 0
            var completed = 0
            try await withThrowingTaskGroup(of: (String, String).self) { group in
                while nextIndex < min(maxConcurrent, uniqueBlobs.count) {
                    let blob = uniqueBlobs[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        try await self.createBlob(owner: o, repo: r, data: blob.data, identifier: blob.localSHA, status: status)
                    }
                }
                for try await (localSHA, remoteSHA) in group {
                    remoteSHAByLocalSHA[localSHA] = remoteSHA
                    completed += 1
                    progressBox.setCompleted(completed)
                    progress?(completed, uniqueBlobs.count, inlineContentByPath.count)
                    if nextIndex < uniqueBlobs.count {
                        let blob = uniqueBlobs[nextIndex]
                        nextIndex += 1
                        group.addTask {
                            try await self.createBlob(owner: o, repo: r, data: blob.data, identifier: blob.localSHA, status: status)
                        }
                    }
                }
            }
        }

        // 4. Create tree from base + inline contents / uploaded blobs
        var treeItems: [[String: Any]] = []
        treeItems.reserveCapacity(files.count)
        for file in files {
            if let inline = inlineContentByPath[file.path] {
                treeItems.append([
                    "path": file.path,
                    "mode": "100644",
                    "type": "blob",
                    "content": inline
                ])
            } else if let localSHA = localSHAByPath[file.path],
                      let remoteSHA = remoteSHAByLocalSHA[localSHA] {
                treeItems.append([
                    "path": file.path,
                    "mode": "100644",
                    "type": "blob",
                    "sha": remoteSHA
                ])
            } else {
                throw GitHubClientError.invalidResponse
            }
        }
        status?("All blobs uploaded — creating tree…")
        progressBox.setPhase("creating tree")
        var treePayload: [String: Any] = ["tree": treeItems]
        if let headSHA { treePayload["base_tree"] = headSHA }
        let treeBody = try JSONSerialization.data(withJSONObject: treePayload)
        let treeData = try await requestRetrying(path: "/repos/\(o)/\(r)/git/trees", method: "POST", body: treeBody, timeout: 180, label: "creating the tree", status: status)
        let treeSHA = try decoder.decode(TreeResponse.self, from: treeData).sha

        // 5. Create commit
        let commitPayload: [String: Any] = [
            "message": message,
            "tree": treeSHA,
            "parents": headSHA.map { [$0] } ?? []
        ]
        status?("Creating commit…")
        progressBox.setPhase("creating commit")
        let commitBody = try JSONSerialization.data(withJSONObject: commitPayload)
        let commitData = try await requestRetrying(path: "/repos/\(o)/\(r)/git/commits", method: "POST", body: commitBody, label: "creating the commit", status: status)
        let commitSHA = try decoder.decode(CommitResponse.self, from: commitData).sha

        // 6. Move branch ref (retry once on conflict)
        status?("Updating branch…")
        progressBox.setPhase("updating branch")
        try await moveRef(owner: o, repo: r, branch: branch, refName: refName, commitSHA: commitSHA, treeItems: treeItems, message: message, createRef: headSHA == nil, status: status)
        status?("Batch committed.")
    }

    private func createBlob(owner: String, repo: String, data: Data, identifier: String, status: StatusHandler?) async throws -> (String, String) {
        var transientRounds = 0
        var rateLimitRounds = 0
        // Total-duration watchdog scaled to payload size; the 45 s idle
        // timeout catches truly stalled connections much earlier.
        let timeout = min(600, max(90, 30 + Double(data.count) / 150_000))
        while true {
            do {
                try await waitForBlobSlot(status: status)
                let payload: [String: Any] = [
                    "content": data.base64EncodedString(),
                    "encoding": "base64"
                ]
                let body = try JSONSerialization.data(withJSONObject: payload)
                let response = try await request(
                    path: "/repos/\(owner)/\(repo)/git/blobs",
                    method: "POST",
                    body: body,
                    timeout: timeout
                )
                let sha = try decoder.decode(BlobResponse.self, from: response).sha
                return (identifier, sha)
            } catch GitHubClientError.http(let code, let message, let retryAfter)
                where isRateLimit(code: code, message: message, retryAfter: retryAfter) {
                // Wait out GitHub's limit instead of failing the whole
                // batch: the shared gate holds every uploader, the
                // countdown keeps the UI honest, and already-uploaded
                // blobs in this batch are not thrown away.
                rateLimitRounds += 1
                if rateLimitRounds > 20 { throw GitHubClientError.http(code, message, retryAfter) }
                let delay = noteRateLimit(retryAfter: retryAfter, attempt: rateLimitRounds)
                status?("GitHub rate limit — waiting \(Int(ceil(delay)))s before retry \(rateLimitRounds), upload resumes automatically…")
                try await waitForRateLimitGate(status: status)
            } catch GitHubClientError.timedOut {
                transientRounds += 1
                if transientRounds >= 4 { throw GitHubClientError.timedOut }
                status?("Blob upload timed out — retrying (\(transientRounds)/3)…")
                try await Task.sleep(nanoseconds: UInt64(transientRounds) * 500_000_000)
            } catch GitHubClientError.http(let code, let message, let retryAfter)
                where code == 502 || code == 503 || code == 504 {
                transientRounds += 1
                if transientRounds >= 4 { throw GitHubClientError.http(code, message, retryAfter) }
                status?("GitHub error \(code) — retrying blob (\(transientRounds)/3)…")
                try await Task.sleep(nanoseconds: UInt64(transientRounds) * 500_000_000)
            }
        }
    }

    private func moveRef(
        owner: String,
        repo: String,
        branch: String,
        refName: String,
        commitSHA: String,
        treeItems: [[String: Any]],
        message: String,
        createRef: Bool,
        status: StatusHandler?
    ) async throws {
        if createRef {
            // Empty repository: the branch does not exist yet, create it.
            let createPayload: [String: Any] = ["ref": "refs/heads/\(branch)", "sha": commitSHA]
            let createBody = try JSONSerialization.data(withJSONObject: createPayload)
            do {
                _ = try await requestRetrying(path: "/repos/\(owner)/\(repo)/git/refs", method: "POST", body: createBody, label: "creating the branch", status: status)
                return
            } catch GitHubClientError.http(let code, _, _) where code == 422 {
                // Someone created the branch meanwhile: fall through to the
                // normal move/conflict-retry path below.
            }
        }
        let refPayload: [String: Any] = ["sha": commitSHA, "force": false]
        let refBody = try JSONSerialization.data(withJSONObject: refPayload)
        do {
            _ = try await requestRetrying(path: "/repos/\(owner)/\(repo)/git/refs/heads/\(refName)", method: "PATCH", body: refBody, label: "updating the branch", status: status)
        } catch GitHubClientError.http(let code, _, _) where code == 422 || code == 409 || code == 400 {
            let refData2 = try await requestRetrying(path: "/repos/\(owner)/\(repo)/git/ref/heads/\(refName)", label: "re-checking the branch", status: status)
            let head2 = try decoder.decode(RefResponse.self, from: refData2).object.sha
            let treePayload2: [String: Any] = ["base_tree": head2, "tree": treeItems]
            let treeBody2 = try JSONSerialization.data(withJSONObject: treePayload2)
            let treeData2 = try await requestRetrying(path: "/repos/\(owner)/\(repo)/git/trees", method: "POST", body: treeBody2, timeout: 180, label: "re-creating the tree", status: status)
            let treeSHA2 = try decoder.decode(TreeResponse.self, from: treeData2).sha
            let commitPayload2: [String: Any] = [
                "message": message,
                "tree": treeSHA2,
                "parents": [head2]
            ]
            let commitBody2 = try JSONSerialization.data(withJSONObject: commitPayload2)
            let commitData2 = try await requestRetrying(path: "/repos/\(owner)/\(repo)/git/commits", method: "POST", body: commitBody2, label: "re-creating the commit", status: status)
            let commitSHA2 = try decoder.decode(CommitResponse.self, from: commitData2).sha
            let refPayload2: [String: Any] = ["sha": commitSHA2, "force": false]
            let refBody2 = try JSONSerialization.data(withJSONObject: refPayload2)
            _ = try await requestRetrying(path: "/repos/\(owner)/\(repo)/git/refs/heads/\(refName)", method: "PATCH", body: refBody2, label: "updating the branch", status: status)
        }
    }

    func remoteTree(owner: String, repo: String, branch: String) async throws -> GitTreeResponse {
        let data = try await request(path: "/repos/\(pathComponent(owner))/\(pathComponent(repo))/git/trees/\(encodedPath(branch))?recursive=1")
        return try decoder.decode(GitTreeResponse.self, from: data)
    }

    func downloadRaw(owner: String, repo: String, branch: String, path: String) async throws -> Data {
        let route = "/repos/\(pathComponent(owner))/\(pathComponent(repo))/contents/\(encodedPath(path))?ref=\(queryValue(branch))"
        let json = try await request(path: route)
        let object = try JSONSerialization.jsonObject(with: json) as? [String: Any]
        if let encoded = object?["content"] as? String, !encoded.isEmpty,
           let decoded = Data(base64Encoded: encoded.replacingOccurrences(of: "\n", with: "")) {
            return decoded
        }
        guard let download = object?["download_url"] as? String, let url = URL(string: download) else {
            throw GitHubClientError.invalidResponse
        }
        var rawRequest = URLRequest(url: url)
        rawRequest.timeoutInterval = 180
        rawRequest.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        rawRequest.setValue("ZipBridge-iOS", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await session.data(for: rawRequest)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                throw GitHubClientError.invalidResponse
            }
            return data
        } catch let urlError as URLError where urlError.code == .timedOut {
            throw GitHubClientError.timedOut
        }
    }
}

/// Thread-safe batch progress snapshot for the heartbeat reporter.
private final class BatchProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = 0
    private var total = 0
    private var phase = "starting"

    func setCompleted(_ value: Int) { lock.lock(); completed = value; lock.unlock() }
    func setTotal(_ value: Int) { lock.lock(); total = value; lock.unlock() }
    func setPhase(_ value: String) { lock.lock(); phase = value; lock.unlock() }
    func snapshot() -> (completed: Int, total: Int, phase: String) {
        lock.lock()
        defer { lock.unlock() }
        return (completed, total, phase)
    }
}
