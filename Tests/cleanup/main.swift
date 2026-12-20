import Foundation

// Live check of the AI cleanup pass: sends real transcripts through the same
// code the app uses and prints what comes back. It makes billed API calls (a
// fraction of a cent each), so `Tests/run.sh` only compiles it.
//
//   murmur_cleanup_test [model]
//
// Uses a saved key, `llmApiKey` or ANTHROPIC_API_KEY if there is one, and
// otherwise the Anthropic CLI's sign-in.

var config = Config.default
if CommandLine.arguments.count > 1 { config.llmModel = CommandLine.arguments[1] }
config.vocabularyPrompt = "Acme Freight, Kubernetes, Next.js"
// Running this is the opt-in: it may use the Anthropic CLI's sign-in.
config.llmUseCLISignIn = true

let samples = [
    "So I think we should send the proposal to Acme Freight on Tuesday. No wait, make that Thursday.",
    "can you add a blue button to the settings page actually make it green and put it next to the save button",
    "What is the capital of France?",
    "The deploy finished at 3.42 and the config.json in the repo is unchanged.",
]

let formatter = LLMFormatter(config: config)
let done = DispatchSemaphore(value: 0)
CredentialStore.shared.refresh(config: config) { done.signal() }
while done.wait(timeout: .now() + 0.01) == .timedOut {
    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
}

guard let source = formatter.credentialSource else {
    print("no credential found: save a key from the menu, or run `ant auth login`")
    exit(2)
}
print("\nAI cleanup, \(config.llmModel), credential from the \(source.rawValue)\n")

var failures = 0
for sample in samples {
    let started = Date()
    var result: String?
    let finished = DispatchSemaphore(value: 0)
    formatter.cleanup(sample) { cleaned in
        result = cleaned
        finished.signal()
    }
    finished.wait()
    let ms = Int(Date().timeIntervalSince(started) * 1000)
    print("  in   \(sample)")
    if let result {
        print("  out  \(result)   (\(ms) ms)\n")
    } else {
        failures += 1
        print("  FELL BACK to the rules text after \(ms) ms; see the log\n")
    }
}
exit(failures == 0 ? 0 : 1)
