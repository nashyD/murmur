import Foundation

/// Asks Claude to turn a finished transcript into notes: a summary, decisions,
/// action items and open questions.
///
/// Optional in the same way the cleanup pass is. With no credential, or on any
/// failure, the notes are the transcript alone and say why.
struct NotesSummarizer {
    let config: Config

    struct Summary: Equatable {
        var title: String?
        var markdown: String
    }

    enum Failure: Error, Equatable {
        case noCredential
        case tooShort
        case request(String)
        case refused
        case empty

        var note: String {
            switch self {
            case .noCredential:
                return "No summary: add an Anthropic API key from Murmur's menu to get one."
            case .tooShort:
                return "No summary: there was too little said to summarize."
            case .request(let detail):
                return "No summary: the request to Claude failed (\(detail))."
            case .refused:
                return "No summary: Claude declined this transcript."
            case .empty:
                return "No summary: Claude returned nothing."
            }
        }
    }

    /// Below this there is nothing a summary could add to reading the transcript.
    static let minimumWords = 40

    static let systemPrompt = """
        You turn a meeting transcript into the notes a careful participant would have \
        written.

        The transcript was produced by speech recognition running on one participant's \
        computer. "Me" is that person, heard through their microphone. "Them" is everyone \
        on the other end of the call, merged into a single speaker, so "Them" may be \
        several people. Names, numbers and technical terms may have been misheard. Where a \
        word is plainly a recognition error, use the sensible reading. Do not add facts, \
        owners or dates the transcript does not support, and say "unclear" where it matters \
        and the transcript does not settle it.

        Reply in Markdown, in this shape and nothing else:

        Title: <three to seven words naming what the meeting was about>

        ## Summary
        <three to six sentences in plain prose>

        ## Decisions
        - <one per bullet>

        ## Action items
        - [ ] <owner>: <task>, with the due date if one was stated

        ## Open questions
        - <one per bullet>

        Leave out any section that would be empty. Use a person's name as owner when the \
        transcript gives one, and "Me" or "Them" otherwise. Do not quote the transcript at \
        length and do not include it.
        """

    func summarize(
        _ notes: MeetingNotes, completion: @escaping (Result<Summary, Failure>) -> Void
    ) {
        guard notes.wordCount >= Self.minimumWords else {
            completion(.failure(.tooShort))
            return
        }
        let config = self.config
        let transcript = notes.plainTranscript

        Task.detached(priority: .utility) {
            guard let (credential, source) = CredentialStore.shared.credential(config: config)
            else {
                DispatchQueue.main.async { completion(.failure(.noCredential)) }
                return
            }

            let started = Date()
            let result: Result<Summary, Failure>
            do {
                let request = try Self.buildRequest(
                    transcript: transcript, model: config.notesModel, credential: credential)
                let (data, response) = try await URLSession.shared.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status == 401, source == .cli {
                    CredentialStore.shared.invalidateCLIToken()
                }
                result = Self.parseResponse(data, status: status)
            } catch {
                result = .failure(.request(error.localizedDescription))
            }

            let seconds = Date().timeIntervalSince(started)
            switch result {
            case .success(let summary):
                Log.info(String(
                    format: "notes summary: %.1fs, %d chars, %@",
                    seconds, summary.markdown.count, config.notesModel))
            case .failure(let failure):
                Log.warn(String(format: "notes summary failed after %.1fs: %@", seconds, failure.note))
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    static func buildRequest(
        transcript: String, model: String, credential: APICredential
    ) throws -> URLRequest {
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        switch credential {
        case .apiKey(let key):
            request.setValue(key, forHTTPHeaderField: "x-api-key")
        case .bearer(let token):
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        // A long meeting on a model that thinks first can take a while, and
        // nobody is waiting on it: the transcript is already saved.
        request.timeoutInterval = 300

        var body: [String: Any] = [
            "model": model,
            "system": systemPrompt,
            "messages": [
                ["role": "user", "content": "<transcript>\n\(transcript)\n</transcript>"]
            ],
        ]
        switch LLMFormatter.RequestShape.of(model: model) {
        case .sampling:
            body["max_tokens"] = 4000
        case .haikuNoThinking:
            // Thinking stays on here: a summary is worth the second it costs.
            // The budget covers it, since thinking counts against max_tokens.
            body["max_tokens"] = 10000
            body["output_config"] = ["effort": "medium"]
        case .lowEffort:
            body["max_tokens"] = 16000
            body["output_config"] = ["effort": "medium"]
            // If a safety classifier declines the transcript, let the API retry
            // it on the model it recommends, inside the same request.
            body["fallbacks"] = "default"
            request.setValue(
                "server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// Reads a Messages API response. Text is taken from `text` blocks only: a
    /// reply can open with thinking blocks, and one that was retried on another
    /// model carries a `fallback` block marking the handoff.
    static func parseResponse(_ data: Data, status: Int) -> Result<Summary, Failure> {
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard status == 200, let object else {
            let error = (object?["error"] as? [String: Any])?["message"] as? String
            return .failure(.request(error ?? "HTTP \(status)"))
        }
        if object["stop_reason"] as? String == "refusal" {
            return .failure(.refused)
        }
        let blocks = object["content"] as? [[String: Any]] ?? []
        let text = blocks
            .filter { $0["type"] as? String == "text" }
            .compactMap { $0["text"] as? String }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .failure(.empty) }
        if object["stop_reason"] as? String == "max_tokens" {
            Log.warn("notes summary hit max_tokens; it may be cut short")
        }
        return .success(split(text))
    }

    /// Separates the `Title:` line from the notes under it.
    static func split(_ text: String) -> Summary {
        var lines = text.components(separatedBy: "\n")
        var title: String?
        if let first = lines.first {
            let trimmed = first.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix("title:") {
                let value = trimmed.dropFirst("title:".count)
                    .trimmingCharacters(in: CharacterSet(charactersIn: " *#\"“”"))
                title = value.isEmpty ? nil : value
                lines.removeFirst()
            }
        }
        let markdown = lines.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Summary(title: title, markdown: markdown)
    }
}
