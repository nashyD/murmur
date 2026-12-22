import CryptoKit
import Foundation

/// Where speech models live on disk and where they come from.
///
/// The models are the ggml conversions of OpenAI's Whisper published in the
/// whisper.cpp repository on Hugging Face (MIT). Each one is pinned to a
/// checksum, so a download that was cut off or tampered with is never loaded.
enum ModelStore {
    struct KnownModel {
        let fileName: String
        let megabytes: Int
        let sha256: String
        let note: String

        var url: URL {
            // MURMUR_MODEL_BASE_URL points the download at a mirror. The file
            // still has to match the checksum above, wherever it came from.
            let mirror = ProcessInfo.processInfo.environment["MURMUR_MODEL_BASE_URL"] ?? ""
            let base = mirror.isEmpty
                ? "https://huggingface.co/ggerganov/whisper.cpp/resolve/main"
                : mirror.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return URL(string: "\(base)/\(fileName)")!
        }
    }

    static let known: [KnownModel] = [
        KnownModel(
            fileName: "ggml-large-v3-turbo.bin", megabytes: 1625,
            sha256: "1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69",
            note: "Full precision."),
        KnownModel(
            fileName: "ggml-large-v3-turbo-q8_0.bin", megabytes: 874,
            sha256: "317eb69c11673c9de1e1f0d459b253999804ec71ac4c23c17ecf5fbe24e259a1",
            note: "8-bit. About half the memory, and as accurate. The default."),
        KnownModel(
            fileName: "ggml-large-v3-turbo-q5_0.bin", megabytes: 574,
            sha256: "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2",
            note: "5-bit. About a third of the memory."),
    ]

    static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("Murmur/models", isDirectory: true)
    }

    /// The one a new install downloads.
    static let standard = known[1]

    /// A full-precision copy from an earlier version is used where it is, so
    /// nobody has to download the model a second time.
    static var defaultModelPath: String {
        let paths = [standard, known[0]].map { directory.appendingPathComponent($0.fileName).path }
        return paths.first { FileManager.default.fileExists(atPath: $0) } ?? paths[0]
    }

    /// The model a path refers to, judged by file name, if it is one that can
    /// be fetched. A path to anything else is the user's own file.
    static func knownModel(forPath path: String) -> KnownModel? {
        let name = (path as NSString).lastPathComponent
        return known.first { $0.fileName == name }
    }

    static func sha256(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 4 << 20) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Fetches one model into place, reporting progress as it goes.
final class ModelDownloader: NSObject, URLSessionDownloadDelegate {
    enum Failure: Error {
        case network(String)
        case checksum
        case disk(String)

        var message: String {
            switch self {
            case .network(let detail): return "Download failed: \(detail)"
            case .checksum: return "The download did not match its checksum and was discarded"
            case .disk(let detail): return "Could not save the model: \(detail)"
            }
        }
    }

    private let model: ModelStore.KnownModel
    private let destination: URL
    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var outcome: Result<Void, Failure>?
    private var cancelled = false
    private var lastReport = Date.distantPast

    /// Fraction complete, 0...1. Called on the main queue.
    var onProgress: ((Double) -> Void)?
    /// Called once, on the main queue.
    var onFinish: ((Result<Void, Failure>) -> Void)?

    init(model: ModelStore.KnownModel, destination: URL) {
        self.model = model
        self.destination = destination
    }

    func start() {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 6 * 3600
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        self.session = session
        Log.info("downloading \(model.fileName) (\(model.megabytes) MB)")
        let task = session.downloadTask(with: model.url)
        self.task = task
        task.resume()
    }

    /// Stops the download. Nothing is reported afterwards: the person who
    /// cancelled does not need to be told it did not finish.
    func cancel() {
        cancelled = true
        task?.cancel()
        session?.invalidateAndCancel()
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let expected = totalBytesExpectedToWrite > 0
            ? totalBytesExpectedToWrite
            : Int64(model.megabytes) << 20
        let fraction = min(1, Double(totalBytesWritten) / Double(expected))
        // A fast connection reports a thousand times a second. Ten is plenty
        // for a progress bar and leaves the main thread alone.
        let now = Date()
        guard fraction >= 1 || now.timeIntervalSince(lastReport) >= 0.1 else { return }
        lastReport = now
        DispatchQueue.main.async { [weak self] in self?.onProgress?(fraction) }
    }

    /// The temporary file is deleted when this returns, so the checksum and the
    /// move both have to happen here.
    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
            outcome = .failure(.network("the server answered \(http.statusCode)"))
            return
        }
        do {
            guard try ModelStore.sha256(ofFileAt: location) == model.sha256 else {
                outcome = .failure(.checksum)
                return
            }
            let manager = FileManager.default
            try manager.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            if manager.fileExists(atPath: destination.path) {
                try manager.removeItem(at: destination)
            }
            try manager.moveItem(at: location, to: destination)
            outcome = .success(())
        } catch {
            outcome = .failure(.disk(error.localizedDescription))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let result: Result<Void, Failure>
        if let outcome {
            result = outcome
        } else if let error {
            result = .failure(.network(error.localizedDescription))
        } else {
            result = .failure(.network("no file arrived"))
        }
        session.finishTasksAndInvalidate()
        guard !cancelled else {
            Log.info("model download cancelled")
            return
        }
        switch result {
        case .success: Log.info("model downloaded and verified: \(model.fileName)")
        case .failure(let failure): Log.error(failure.message)
        }
        DispatchQueue.main.async { [weak self] in self?.onFinish?(result) }
    }
}
