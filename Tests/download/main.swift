import Foundation

// Fetches the default model the way the first-run window does and reports what
// happened. Point MURMUR_MODEL_BASE_URL at a local server to test without
// pulling 1.6 GB across the internet:
//
//   cd models && python3 -m http.server 8765 --bind 127.0.0.1
//   MURMUR_MODEL_BASE_URL=http://127.0.0.1:8765 murmur_download_test /tmp/out.bin
//
// Exit 0 means the file arrived, matched its checksum and is in place.

guard CommandLine.arguments.count > 1 else {
    print("usage: murmur_download_test <destination-file>")
    exit(2)
}
let destination = URL(fileURLWithPath: CommandLine.arguments[1])
let model = ModelStore.known[0]
print("fetching \(model.url.absoluteString)")

let downloader = ModelDownloader(model: model, destination: destination)
var lastTenth = -1
var ticks = 0
var finished: Result<Void, ModelDownloader.Failure>?
downloader.onProgress = { fraction in
    ticks += 1
    let tenth = Int(fraction * 10)
    if tenth != lastTenth {
        lastTenth = tenth
        print(String(format: "  %3.0f%%", fraction * 100))
    }
}
downloader.onFinish = { finished = $0 }
let started = Date()
downloader.start()
while finished == nil {
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
}

let exists = FileManager.default.fileExists(atPath: destination.path)
switch finished! {
case .success:
    print(String(format: "ok: verified and in place after %.1f s, %d progress updates",
                 Date().timeIntervalSince(started), ticks))
    exit(exists ? 0 : 1)
case .failure(let failure):
    print("failed: \(failure.message)")
    print("file left at destination: \(exists)")
    exit(1)
}
