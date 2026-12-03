import Security
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Prepared game files downloaded automatically on first launch, or imported from a custom link.
/// Both routes use the game's checked importer. Raw Java assets are prepared on a computer.
@MainActor
final class GameFilesDownload: NSObject, ObservableObject {
    enum State: Equatable {
        case idle
        case downloading(received: Int64, total: Int64)
        case installing
        case done(String)
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published var link: String = UserDefaults.standard.string(forKey: "gameFilesLink") ?? ""
    @Published var token: String = Keychain.read() ?? ""

    typealias ImportArchive = @MainActor (String) async -> [String: Any]
    private let importArchive: ImportArchive
    private let automaticSource: @MainActor () async -> [String: Any]
    private var automaticAttempted = false
    // Same packed-ZIP limit as horizon_client::import::MAX_PACKED. Enforce
    // it during transfer, before an oversized archive fills the sandbox.
    private nonisolated static let maximumArchiveBytes: Int64 = 2 << 30
    /// How many times a transfer that stopped on its own (a timeout, a dropped connection) is picked
    /// up again before the player is told. A prepared tree is ~400 MB, and a phone that changes
    /// network or sleeps mid-transfer should not start over each time.
    private nonisolated static let retries = 4
    private var resourcesOnly = false
    private var resolvingAutomatic = false
    private var attempt = UUID()
    private var session: URLSession?
    /// The transfer in flight, kept so a retry after a resume that failed starts from the same request.
    private var transfer: URLRequest?
    /// Whether the transfer in flight continues an earlier one (it asked the server for the rest).
    private var resumed = false
    /// How many more times a transfer that stopped on its own is picked up again.
    private var retriesLeft = GameFilesDownload.retries

    init(importArchive: @escaping ImportArchive = { await Bridge.send($0, timeout: Bridge.importTimeout) },
         automaticSource: @escaping @MainActor () async -> [String: Any] = { await Bridge.send("game-files-source") }) {
        self.importArchive = importArchive
        self.automaticSource = automaticSource
        super.init()
    }
    private var background: UIBackgroundTaskIdentifier = .invalid

    var busy: Bool {
        if resolvingAutomatic { return true }
        switch state {
        case .downloading, .installing: return true
        default: return false
        }
    }

    /// Only automatic setup failures belong in the Play panel. Custom-link and
    /// local-file errors remain in their own setup UI.
    var automaticFailure: String? {
        guard resourcesOnly, case let .failed(message) = state else { return nil }
        return message
    }

    /// Where a finished download waits for the importer; it consumes the file.
    private nonisolated static var destination: URL {
        GameFolder.documents.appendingPathComponent("horizon-download-\(UUID().uuidString).zip")
    }

    func start() {
        guard !busy else { return }
        attempt = UUID()
        resourcesOnly = false
        let text = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", url.host != nil
        else {
            state = .failed("That is not a web link. It starts with https:// (or http:// on your own network).")
            return
        }
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try Keychain.write(token.isEmpty ? nil : token)
        } catch {
            state = .failed(error.localizedDescription)
            return
        }
        UserDefaults.standard.set(text, forKey: "gameFilesLink")
        begin(url: url, token: token.isEmpty ? nil : token)
    }

    /// Background setup: the automatic download starts once, and only while the game files are
    /// missing. A failure stays on the card for the player to retry (`startAutomatic`).
    func startAutomaticallyIfNeeded() async {
        guard !automaticAttempted, !GameFolder.hasGameFiles else { return }
        await startAutomatic()
    }

    /// The card's Download button: the only way a network transfer starts, since downloading is
    /// the player's choice.
    func startAutomatic() async {
        guard !busy else { return }
        automaticAttempted = true
        resourcesOnly = true
        resolvingAutomatic = true
        attempt = UUID()
        let generation = attempt
        // Every way out clears the flag, so a generation retired under the request (a cancel, a manual
        // import) cannot leave the panel busy forever. A newer attempt owns the flag and keeps it.
        defer { if generation == attempt { resolvingAutomatic = false } }
        state = .downloading(received: 0, total: 0)
        let answer = await automaticSource()
        guard generation == attempt else { return }
        guard !Task.isCancelled else { state = .idle; return }
        // A cable/manual import can finish while the source request is pending.
        guard !GameFolder.hasGameFiles else { state = .done("Game files are already installed."); return }
        guard let text = answer["url"] as? String, let url = URL(string: text),
              ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else {
            state = .failed(answer.error ?? "The automatic download is unavailable. Retry or use a download link.")
            return
        }
        // A custom link's token belongs only to that link, never the public source.
        begin(url: url, token: nil)
    }

    /// Install a ZIP the player picked in Files: game files, a world or a resource pack, as the game's
    /// importer recognizes it. The automatic setup keeps its resource-only command; this one is generic
    /// because the picker offers whatever archive the player has.
    func importChosen(_ url: URL) async {
        guard !busy else { return }
        resourcesOnly = false
        attempt = UUID()
        let generation = attempt
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let local = Self.destination
        defer { try? FileManager.default.removeItem(at: local) }
        state = .installing
        do {
            // Files providers may need to hydrate a large ZIP. Keep that I/O off
            // the main actor, and reject oversized files before duplicating them.
            try await Task.detached(priority: .utility) {
                var source = url
                source.removeAllCachedResourceValues()
                let values = try source.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                guard values.isRegularFile == true,
                      let size = values.fileSize, Int64(size) <= Self.maximumArchiveBytes else {
                    throw CocoaError(.fileReadTooLarge)
                }
                try FileManager.default.copyItem(at: url, to: local)
            }.value
            guard generation == attempt, !Task.isCancelled else { return }
            let answer = await importArchive("import \(local.path)")
            guard generation == attempt else { return }
            if let error = answer.error { state = .failed(error); Haptics.failed() }
            else { state = .done(Self.describe(answer)); Haptics.done() }
        } catch {
            guard generation == attempt, !Task.isCancelled else { return }
            state = .failed(error.localizedDescription)
            Haptics.failed()
        }
    }

    private func begin(url: URL, token: String?) {
        var request = URLRequest(url: url)
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        transfer = request
        resumed = false
        retriesLeft = Self.retries
        // A prepared tree is ~600 MB: ask for the time to finish if the player looks away.
        background = UIApplication.shared.beginBackgroundTask(withName: "Horizon game files") { [weak self] in
            let download = self
            // The time is up: the app is about to be suspended, and a URLSession left running would
            // keep the transfer and answer on resume. Take the same way out as a cancel, which
            // invalidates the session (no late answer is taken) and lets the time go.
            Task { @MainActor in download?.cancel() }
        }
        let configuration = URLSessionConfiguration.default
        // Issue #24: a phone that lost its network was told "Request timed out" at once. Wait for
        // the network to come back instead of failing, and give a slow link the time between
        // packets a ~400 MB archive needs (the default 60 s of silence is not enough on a weak
        // connection).
        configuration.waitsForConnectivity = true
        configuration.timeoutIntervalForRequest = 120
        configuration.timeoutIntervalForResource = 6 * 60 * 60
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        self.session = session
        state = .downloading(received: 0, total: 0)
        session.downloadTask(with: request).resume()
    }

    func cancel() {
        attempt = UUID()
        resolvingAutomatic = false
        session?.invalidateAndCancel()
        session = nil
        transfer = nil
        state = .idle
        endBackground()
    }

    private func endBackground() {
        if background != .invalid {
            UIApplication.shared.endBackgroundTask(background)
            background = .invalid
        }
    }

    private func finished(_ outcome: Result<URL, Error>, from source: URLSession) async {
        guard session === source else {
            if case let .success(file) = outcome { try? FileManager.default.removeItem(at: file) }
            return
        }
        let generation = attempt
        session?.finishTasksAndInvalidate()
        session = nil
        transfer = nil
        switch outcome {
        case let .failure(error):
            state = .failed(Self.describeFailure(error))
            Haptics.failed()
        case let .success(file):
            defer { try? FileManager.default.removeItem(at: file) }
            // A 200 answer can still be a web page (a sign-in wall, an error page) saved under the link's
            // name; the importer would only say it found no EOCD. Say what actually arrived.
            guard Self.looksLikeZip(file) else {
                state = .failed("That link returned a web page, not a ZIP archive. Paste the link that downloads the ZIP itself.")
                Haptics.failed()
                break
            }
            // A manual/cable import can also finish after the HTTP transfer began.
            guard !resourcesOnly || !GameFolder.hasGameFiles else {
                state = .done("Game files are already installed.")
                break
            }
            state = .installing
            let command = resourcesOnly ? "import-game-files" : "import"
            let answer = await importArchive("\(command) \(file.path)")
            guard generation == attempt else { return }
            if let error = answer.error {
                state = .failed(error)
                Haptics.failed()
            } else {
                state = .done(Self.describe(answer))
                Haptics.done()
            }
        }
        endBackground()
    }

    /// The bytes a ZIP starts with (`PK` and a 03/05/07 record) or the start of a web page, a JSON error
    /// or an empty file. Only a hint for a friendlier message: the importer still checks the archive.
    private nonisolated static func looksLikeZip(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let head = Array((try? handle.read(upToCount: 4)) ?? Data())
        return head.count == 4 && head[0] == 0x50 && head[1] == 0x4B
            && (head[2] == 0x03 || head[2] == 0x05 || head[2] == 0x07)
    }

    /// Whether a stopped transfer may come back: the timeouts and dropped links a phone sees when
    /// it changes network or the screen locks. A server that answered (404, 401) is not retried.
    private nonisolated static func isTransient(_ error: Error) -> Bool {
        let ns = error as NSError
        guard ns.domain == NSURLErrorDomain else { return false }
        return [NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost, NSURLErrorNotConnectedToInternet,
                NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed,
                NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff, NSURLErrorCallIsActive]
            .contains(ns.code)
    }

    /// What a stopped transfer says on the card: the system's own words, or a plain one for the
    /// failures a phone sees most.
    private nonisolated static func describeFailure(_ error: Error) -> String {
        if error is DownloadError { return error.localizedDescription }
        let ns = error as NSError
        guard ns.domain == NSURLErrorDomain else { return error.localizedDescription }
        switch ns.code {
        case NSURLErrorTimedOut:
            return "The download timed out. Check the connection and try again: it picks up from where it stopped."
        case NSURLErrorNotConnectedToInternet:
            return "This device is offline. Connect to Wi-Fi and try again."
        case NSURLErrorNetworkConnectionLost:
            return "The connection dropped. Try again: the download picks up from where it stopped."
        case NSURLErrorDataNotAllowed:
            return "This network does not allow downloads. Use Wi-Fi and try again."
        case NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost, NSURLErrorDNSLookupFailed:
            return "The download server could not be reached. Check the connection and try again."
        default:
            return error.localizedDescription
        }
    }

    private static func describe(_ answer: [String: Any]) -> String {
        let name = answer["name"] as? String ?? ""
        switch answer["kind"] as? String {
        case "resources":
            return GameFolder.hasGameFiles
                ? "Game files installed. If the game was already running, close Horizon and open it again to use them."
                : "Game files installed."
        case "world": return "World \(name) added."
        case "resource_pack": return "Resource pack \(name) added."
        default: return "Installed."
        }
    }
}

extension GameFilesDownload: URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64,
                                totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let oversized = totalBytesWritten > Self.maximumArchiveBytes || totalBytesExpectedToWrite > Self.maximumArchiveBytes
        if oversized { downloadTask.cancel() }
        Task { @MainActor in
            guard self.session === session else { return }
            if oversized {
                self.cancel()
                self.state = .failed("The archive exceeds the 2 GiB game-file limit.")
                return
            }
            self.state = .downloading(received: totalBytesWritten, total: max(totalBytesExpectedToWrite, 0))
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        // The file at `location` is gone once this returns: move it now, on this queue.
        let outcome: Result<URL, Error>
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 200
        if downloadTask.countOfBytesReceived > Self.maximumArchiveBytes || downloadTask.countOfBytesExpectedToReceive > Self.maximumArchiveBytes {
            outcome = .failure(DownloadError("The archive exceeds the 2 GiB game-file limit."))
        } else if !(200..<300).contains(status) {
            let reason = status == 401 || status == 403
                ? "The server refused the download (\(status)): check the access token."
                : "The server answered \(status) \(HTTPURLResponse.localizedString(forStatusCode: status))."
            outcome = .failure(DownloadError(reason))
        } else {
            do {
                let destination = Self.destination
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: location, to: destination)
                outcome = .success(destination)
            } catch {
                outcome = .failure(error)
            }
        }
        Task { @MainActor in await self.finished(outcome, from: session) }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let oversized = task.countOfBytesReceived > Self.maximumArchiveBytes || task.countOfBytesExpectedToReceive > Self.maximumArchiveBytes
        let failure: Error = oversized ? DownloadError("The archive exceeds the 2 GiB game-file limit.") : error
        // What the server sent after the part already here, when it can send the rest.
        let resume: Data? = oversized
            ? nil
            : (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        Task { @MainActor in
            guard self.session === session else { return }
            // A connection that came and went is picked up again rather than shown as a failure:
            // with the rest of the file, or from the start when the server cannot send a part.
            let ns = error as NSError
            let again = !oversized && self.retriesLeft > 0
                && (Self.isTransient(error) || (self.resumed && ns.domain == NSURLErrorDomain))
            if again {
                self.retriesLeft -= 1
                let continueFrom = !self.resumed ? resume : nil
                self.resumed = continueFrom != nil
                let next = continueFrom.map { session.downloadTask(withResumeData: $0) }
                    ?? self.transfer.map { session.downloadTask(with: $0) }
                if let next {
                    next.resume()
                    return
                }
            }
            await self.finished(.failure(failure), from: session)
        }
    }
}

private struct DownloadError: LocalizedError {
    let errorDescription: String?
    init(_ reason: String) { errorDescription = reason }
}

/// The access token, kept in the keychain rather than in preferences.
private enum Keychain {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "dev.horizon.launcher",
        kSecAttrAccount as String: "game-files-token",
    ]

    static func read() -> String? {
        var item: CFTypeRef?
        var search = query
        search[kSecReturnData as String] = true
        guard SecItemCopyMatching(search as CFDictionary, &item) == errSecSuccess, let data = item as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    static func write(_ token: String?) throws {
        guard let token else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw storageError() }
            return
        }
        // Never remove a working credential before its replacement is saved.
        let values: [String: Any] = [kSecValueData as String: Data(token.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock]
        var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            values.forEach { item[$0.key] = $0.value }
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw storageError() }
    }

    private static func storageError() -> DownloadError {
        DownloadError("The download credential could not be updated securely. Unlock this device and try again.")
    }
}

// MARK: - The card

/// Get the game files: the link, the token, the progress and what happened.
struct GameFilesCard: View {
    @ObservedObject var download: GameFilesDownload
    /// The game has none yet: say so first.
    var missing: Bool
    var setupHelp: (() -> Void)? = nil
    @State private var fileIssue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: missing ? "exclamationmark.triangle.fill" : "arrow.down.circle.fill")
                    .foregroundStyle(missing ? Theme.warn : Theme.accentText)
                Text(missing ? "Game files needed" : "Download game files")
                    .font(Theme.pixel(18)).foregroundStyle(Theme.text)
            }
            if missing {
                Text("Download the game files below, or import a ZIP from Files. They are installed once and kept on this device.")
                    .font(Theme.sans(12)).foregroundStyle(Theme.textMuted)
            }
            progress
            if missing, let setupHelp {
                Button("Other ways to get game files", action: setupHelp)
                    .accessibilityIdentifier("launcher-game-files-help")
            }

            if download.busy {
                SecondaryButton(title: "Cancel", action: download.cancel)
                    .disabled(download.state == .installing)
            } else {
                if missing {
                    PrimaryButton(title: "Download game files", icon: "arrow.down") {
                        Task { await download.startAutomatic() }
                    }
                    .accessibilityIdentifier("launcher-download-game-files")
                }
                SecondaryButton(title: "Import a ZIP from Files", icon: "doc.badge.plus") {
                    chooseFile()
                }
                .accessibilityIdentifier("launcher-import-zip")
            }
            DisclosureGroup(missing ? "Use a download link instead" : "Download from a link") {
                Text("""
                Horizon plays with the files your own Minecraft: Java Edition makes. Prepare them on a computer \
                (horizon-prepare, then pack them as a zip), put the zip somewhere this phone can reach, such as your \
                computer on this Wi-Fi or a server of your own, and paste its link. Worlds and resource packs \
                (.zip) work too.
                """)
                .font(Theme.sans(12)).foregroundStyle(Theme.textMuted)
                .fixedSize(horizontal: false, vertical: true)

                Field(title: "LINK", placeholder: "https://example.com/horizon-26.3.zip", text: $download.link,
                      secure: false)
                Field(title: "ACCESS TOKEN (OPTIONAL)", placeholder: "Sent as a Bearer token", text: $download.token,
                      secure: true)

                PrimaryButton(title: "Download from link", icon: "arrow.down", action: download.start)
                    .disabled(download.busy || download.link.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            Text("Import a ZIP from Files for game files, a world or a resource pack. You can also send it from the game's own screen over Wi-Fi, or drop it into Horizon's folder in the Files app.")
                .font(Theme.sans(11)).foregroundStyle(Theme.textFaint)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(missing ? Theme.noticeBorder : Theme.border))
        .alert("Couldn’t open that ZIP", isPresented: Binding(
            get: { fileIssue != nil }, set: { if !$0 { fileIssue = nil } }
        )) { Button("OK", role: .cancel) {} } message: { Text(fileIssue ?? "") }
    }

    /// The ZIP comes from UIKit's picker: SwiftUI's own draws the Files screen but takes no taps on iOS 15.
    private func chooseFile() {
        DocumentPicker.choose(types: [.zip]) { result in
            switch result {
            case let .success(urls):
                if let url = urls.first { Task { await download.importChosen(url) } }
            case let .failure(error): fileIssue = error.localizedDescription
            }
        }
    }

    @ViewBuilder private var progress: some View {
        switch download.state {
        case .idle:
            EmptyView()
        case let .downloading(received, total):
            VStack(alignment: .leading, spacing: 6) {
                if total > 0 {
                    ProgressView(value: Double(received), total: Double(total)).tint(Theme.accent)
                } else {
                    ProgressView().tint(Theme.accent)
                }
                Text(total > 0
                    ? "\(Self.size(received)) of \(Self.size(total))"
                    : (received > 0 ? "\(Self.size(received)) downloaded" : "Connecting…"))
                    .font(Theme.mono(10)).foregroundStyle(Theme.textMuted)
            }
        case .installing:
            HStack(spacing: 8) {
                ProgressView().tint(Theme.accent)
                Text("Unpacking…").font(Theme.mono(10)).foregroundStyle(Theme.textMuted)
            }
        case let .done(message):
            Label(message, systemImage: "checkmark.circle.fill")
                .font(Theme.sans(12)).foregroundStyle(Theme.ready)
        case let .failed(message):
            // The importer names the step and the path it was refused on, which is longer than a
            // label shows: wrap it, and let it be copied into a report.
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "xmark.octagon.fill").foregroundStyle(Theme.danger)
                Text(message)
                    .font(Theme.sans(12)).foregroundStyle(Theme.danger)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}


/// Recovery appears on an explicit play/setup request, never over background setup.
struct GameFilesRecovery: View {
    @ObservedObject var download: GameFilesDownload
    let version: String
    let signedIn: Bool
    var configureManually: (() -> Void)? = nil
    @State private var fileIssue: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        CompatNavigationStack {
            Form {
                Section {
                    if case let .failed(message) = download.state {
                        Text(download.automaticFailure != nil ? "Automatic file download failed." : "Game-file setup failed.")
                            .font(.headline)
                        Text(message).foregroundStyle(.secondary).textSelection(.enabled)
                        Text("You can retry, or go to Settings → Game files to configure your own files manually.")
                    } else if download.busy {
                        Text("Game files are being set up. You can play when installation finishes.")
                    } else {
                        Text("Horizon needs Minecraft game files before you can play, open a world or join a server.")
                    }
                    Text("You can retry automatic setup below, or prepare and transfer the files from a computer.")
                }
                Section("Download from Mojang with Microsoft") {
                    Text(signedIn
                         ? "Your Microsoft account is signed in here. To prepare game files, also sign in to the Horizon desktop launcher with an account that owns Minecraft: Java Edition."
                         : "On a computer, sign in to the Horizon desktop launcher with a Microsoft account that owns Minecraft: Java Edition.")
                    Text("Choose Download and prepare for Minecraft \(version). The desktop launcher downloads from Mojang and prepares the files for Horizon.")
                    Text("Signing in on this iPad alone does not download or prepare these files yet. Transfer the prepared files using the steps below.")
                        .foregroundStyle(.secondary)
                    Link("Get the Horizon desktop launcher", destination: URL(string: "https://github.com/horizon-rust/horizon/releases")!)
                }
                Section("Prepare or transfer your own files") {
                    if let configureManually {
                        Button("Open Settings → Game files", action: configureManually)
                            .accessibilityIdentifier("launcher-game-files-open-settings")
                    }
                    Text("If Minecraft \(version) is already installed on your computer, use the desktop launcher’s From my install option to prepare it instead.")
                    Text("Export the prepared folder with the desktop game executable:")
                    Text("horizon-client --pack-resources <prepared-folder> --out Horizon-\(version).zip")
                        .font(.footnote.monospaced()).textSelection(.enabled)
                    Text("Replace <prepared-folder> with the folder created by preparation. A Minecraft JAR, world ZIP or resource pack alone cannot replace these files.")
                    Text("Copy the prepared ZIP into Horizon’s Documents folder using Finder or Apple Devices file sharing. You can also put it at a link this iPad can reach and use Download from link below.")
                    Button("Choose prepared ZIP") { chooseFile() }
                        .disabled(download.busy)
                        .accessibilityIdentifier("launcher-import-prepared-files")
                    Text("Choose the ZIP from Files after transferring it. When installation finishes, return to Play. Your worlds and sign-in are kept.")
                    Link("Read game-file transfer instructions", destination: URL(string: "https://github.com/heyskylo/horizon-ios/blob/main/docs/native-client.md#carry-your-game-files-to-a-phone")!)
                }
                Section("Automatic setup or download link") {
                    GameFilesCard(download: download, missing: true)
                }
            }
            .navigationTitle("Game files needed")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .alert("Couldn’t open game files", isPresented: Binding(
            get: { fileIssue != nil }, set: { if !$0 { fileIssue = nil } }
        )) { Button("OK", role: .cancel) {} } message: { Text(fileIssue ?? "") }
        .accessibilityIdentifier("launcher-game-files-recovery")
    }

    private func chooseFile() {
        DocumentPicker.choose(types: [.zip]) { result in
            switch result {
            case let .success(urls):
                if let url = urls.first { Task { await download.importChosen(url) } }
            case let .failure(error): fileIssue = error.localizedDescription
            }
        }
    }
}
