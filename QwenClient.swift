import Foundation

// The backup model, reached through OpenRouter. It answers once Claude
// declines a question, or when it's picked in the app.
actor QwenClient {

    private let endpoint = URL(string: "https://openrouter.ai/api/v1/chat/completions")!
    private let model = "qwen/qwen3-vl-235b-a22b-instruct"

    private let jsonInstruction = """
    Reply with only a JSON object with the keys hasQuestion (true or \
    false), question, answer, and adjust (strings), and declined and \
    sameQuestion (true or false), and nothing else.
    """

    func analyze(frame jpegData: Data, previousQuestion: String) async throws -> ClaudeResponse {
        let key = KandyKaneConfig.openRouterAPIKey
        guard !key.isEmpty else { throw ClaudeError.missingBackupKey }

        let body: [String: Any] = [
            "model": model,
            "max_tokens": 2000,
            "temperature": 0.2,
            "messages": [
                [
                    "role": "system",
                    "content": ClaudeClient.systemPrompt + "\n\n" + jsonInstruction
                ],
                [
                    "role": "user",
                    "content": [
                        [
                            "type": "image_url",
                            "image_url": ["url": "data:image/jpeg;base64," + jpegData.base64EncodedString()]
                        ],
                        [
                            "type": "text",
                            "text": ClaudeClient.promptText(previousQuestion: previousQuestion)
                        ]
                    ]
                ]
            ]
        ]

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 90
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let http = response as? HTTPURLResponse else {
            throw ClaudeError.decodingFailed
        }
        guard (200..<300).contains(http.statusCode) else {
            let apiError = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])
                .flatMap { $0["error"] as? [String: Any] }?["message"] as? String
            throw ClaudeError.badResponse(http.statusCode, apiError)
        }

        guard
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let choices = root["choices"] as? [[String: Any]],
            let message = choices.first?["message"] as? [String: Any],
            let text = message["content"] as? String
        else {
            throw ClaudeError.decodingFailed
        }

        // The model sometimes wraps the JSON in a code block, so read from
        // the first brace to the last.
        guard
            let start = text.firstIndex(of: "{"),
            let end = text.lastIndex(of: "}"),
            let inner = String(text[start...end]).data(using: .utf8),
            let parsed = try? JSONSerialization.jsonObject(with: inner) as? [String: Any]
        else {
            throw ClaudeError.decodingFailed
        }
        guard parsed["declined"] as? Bool != true else { throw ClaudeError.declined }
        return ClaudeResponse(json: parsed)
    }
}
