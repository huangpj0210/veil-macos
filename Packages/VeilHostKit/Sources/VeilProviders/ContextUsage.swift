import VeilEngine

extension JSONValue {
    /// A missing or invalid measurement must not look like an empty context.
    var tokenCount: UInt64? { int.flatMap(UInt64.init(exactly:)) }
}

extension ContextUsage {
    /// Codex and ZCode include cached inputs in the per-request total. Their
    /// running thread/turn totals can be many times larger than the window.
    static func request(_ usage: JSONValue?, window: JSONValue?) -> ContextUsage? {
        guard let usage else { return nil }
        let used: UInt64
        if let total = usage["totalTokens"]?.tokenCount {
            used = total
        } else if let input = usage["inputTokens"]?.tokenCount, let output = usage["outputTokens"]?.tokenCount {
            used = input + output // Both are nonnegative Int64 values.
        } else {
            return nil
        }
        let windowTokens = window?.tokenCount.flatMap { $0 > 0 ? $0 : nil }
        return ContextUsage(usedTokens: used, windowTokens: windowTokens)
    }

    /// Claude and Grok's response_completed report disjoint input buckets.
    /// Thinking is already part of output. Count only the most recent request.
    static func response(_ usage: JSONValue?, window: JSONValue? = nil) -> ContextUsage? {
        guard let usage else { return nil }
        // After an advisor call, top-level usage can count multiple iterations' contexts.
        let sample = usage["iterations"]?.array?.last(where: { $0["type"]?.string == "message" }) ?? usage
        guard let uncached = sample["input_tokens"]?.tokenCount else { return nil }
        var totalInput = uncached
        for key in ["cache_creation_input_tokens", "cache_read_input_tokens"] {
            guard let value = sample[key], !value.isNull else { continue }
            guard let tokens = value.tokenCount, tokens <= UInt64.max - totalInput else { return nil }
            totalInput += tokens
        }
        // Usage without input is a placeholder, not a context measurement.
        guard totalInput > 0 else { return nil }
        var used = totalInput
        if let value = sample["output_tokens"], !value.isNull {
            guard let tokens = value.tokenCount, tokens <= UInt64.max - used else { return nil }
            used += tokens
        }
        let windowTokens = window?.tokenCount.flatMap { $0 > 0 ? $0 : nil }
        return ContextUsage(usedTokens: used, windowTokens: windowTokens)
    }
}
