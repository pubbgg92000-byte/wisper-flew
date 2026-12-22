import Foundation

/// Builds the `prompt` sent with a transcription request. Whisper reads only the last ~224 tokens of it and uses it as
/// "what came before", so a short natural lead sentence plus a glossary biases it towards the user's spellings.
public enum WhisperPromptBuilder {
    /// Whisper's prompt window is 224 tokens; stay well inside it.
    public static let tokenBudget = 190

    /// Common engineering words, offered after the user's own terms when a code editor or terminal is in front.
    public static let technicalTerms = [
        "AWS", "S3", "EC2", "Lambda", "IAM", "CloudWatch", "RDS", "VPC", "Kubernetes", "kubectl", "Docker", "Terraform",
        "GitHub", "Git", "TypeScript", "JavaScript", "Python", "JSON", "API", "SSH", "nginx", "PostgreSQL", "Redis", "CI/CD"
    ]

    public static func lead(for style: ContextStyle) -> String {
        switch style {
        case .code: "Software engineering dictation about code, cloud servers and DevOps. Numbers, versions and identifiers are written as digits and code."
        case .formal: "Professional email or document dictation."
        case .casual: "Casual chat message."
        case .neutral: "Dictation."
        }
    }

    /// A deliberately pessimistic estimate: letters ≈ 0.4 token, digits and punctuation ≈ 0.7 token each.
    public static func estimateTokens(_ text: String) -> Int {
        var total = 0.0
        for scalar in text.unicodeScalars {
            if CharacterSet.letters.contains(scalar) { total += 0.4 }
            else if CharacterSet.whitespaces.contains(scalar) { total += 0.05 }
            else { total += 0.7 }
        }
        return Int(total.rounded(.up))
    }

    /// - Parameters:
    ///   - terms: the user's vocabulary, most important first.
    ///   - profile: optional speaker profile (names/projects go first; short domain hint enriches the lead sentence).
    public static func build(
        style: ContextStyle,
        terms: [String],
        profile: PersonalProfile? = nil,
        tokenBudget: Int = WhisperPromptBuilder.tokenBudget
    ) -> String? {
        var ordered: [String] = []
        var seen = Set<String>()
        func add(_ term: String) {
            let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 40, !trimmed.contains("\n"), seen.insert(trimmed.lowercased()).inserted else { return }
            ordered.append(trimmed)
        }
        profile?.cleanedTerms.forEach(add)
        terms.forEach(add)
        if style == .code { technicalTerms.forEach(add) }
        let domainHint = profile?.whisperDomainHint()
        guard !ordered.isEmpty || style != .neutral || domainHint != nil else { return nil }

        var prompt = lead(for: style)
        if let domainHint {
            let withDomain = prompt + " Topic: " + domainHint + "."
            // Only keep the domain sentence if plenty of room remains for the glossary.
            if estimateTokens(withDomain) <= max(40, tokenBudget - 80) {
                prompt = withDomain
            }
        }
        guard estimateTokens(prompt) <= tokenBudget else { return nil }
        var glossary = ""
        for term in ordered {
            let piece = glossary.isEmpty ? term : ", " + term
            if estimateTokens(prompt + " Glossary: " + glossary + piece + ".") > tokenBudget { continue }
            glossary += piece
        }
        if !glossary.isEmpty { prompt += " Glossary: " + glossary + "." }
        return prompt
    }
}
