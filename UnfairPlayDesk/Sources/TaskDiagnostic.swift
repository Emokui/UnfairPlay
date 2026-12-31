import Foundation

// The alert owns the diagnostic that was current when the error occurred.
struct AlertDiagnostic {
    let detail: String
    let safeDetail: String
    let report: String

    static func independent(_ detail: String, names: [String] = []) -> Self {
        var task = TaskDiagnostic(title: "应用操作", tool: "UnfairPlay")
        task.finish("失败")
        return task.alert(sections: [detail], output: "", secrets: names)
    }
}

// Keep the item separator and summary grammar the same for both screens.
// Unstructured tool output can contain arbitrary blank lines in filenames.
enum IPABatchSummary {
    case verification
    case save
    case export(String)

    func sections(completed: Int, total: Int, cancelled: Bool, issues: [String]) -> [String] {
        let count = "\(completed)/\(total) 份"
        var heading: String
        switch self {
        case .verification: heading = "已通过验证 \(count) IPA。"
        case .save: heading = "已保存 \(count) IPA。"
        case .export(let tag): heading = "已保存 \(count) \(tag) 永久签名 IPA。"
        }
        if cancelled {
            if case .export = self { heading += "\n操作已取消。" }
            else { heading += "\n批次已取消。" }
        }
        var parts = [heading] + issues.prefix(4)
        if issues.count > 4 { parts.append("另有 \(issues.count - 4) 条问题。") }
        return parts
    }

    static func isHeading(_ line: String) -> Bool {
        line.range(of: #"^已(?:保存|通过验证) [0-9]+/[0-9]+ 份 (?:[a-zA-Z0-9]+ 永久签名 )?IPA。$"#,
                   options: .regularExpression) != nil
    }
}

struct TaskDiagnostic {
    private struct Stage {
        let name: String
        let time: TimeInterval
    }

    private static let allowedFields: Set<String> = [
        "time", "level", "phase", "message", "error", "success",
        "elapsed_ms", "previous_stage_ms", "completed", "total"
    ]
    private static let recentOutputLimit = 24_000

    private let started = Date()
    private let uptime = ProcessInfo.processInfo.systemUptime
    private let title: String
    private let tool: String
    private var stages: [Stage] = []
    private var elapsed: TimeInterval?
    private(set) var result = "运行中"
    private var exitStatus: Int32?
    private var signalled = false

    var hasFailedResult: Bool {
        result == "失败" || result == "部分完成" || result == "已取消" || result == "启动失败"
    }

    init(title: String, tool: String) {
        switch tool {
        case "ios-sync": self.title = "设备操作"
        case "ipatool" where title.contains("“"): self.title = "账户操作"
        default: self.title = title
        }
        self.tool = tool
    }

    mutating func resume() {
        result = "运行中"
        elapsed = nil
    }

    mutating func stage(_ name: String) {
        if result == "成功" { resume() }
        guard stages.last?.name != name else { return }
        elapsed = nil
        stages.append(Stage(name: name, time: ProcessInfo.processInfo.systemUptime - uptime))
        if stages.count > 128 { stages.removeFirst() }
    }

    mutating func finish(_ result: String, exitStatus: Int32? = nil, signalled: Bool = false) {
        self.result = result
        elapsed = ProcessInfo.processInfo.systemUptime - uptime
        if let exitStatus {
            self.exitStatus = exitStatus
            self.signalled = signalled
        }
    }

    func report(detail: String, output: String, secrets: [String]) -> String {
        alert(sections: [detail], output: output, secrets: secrets).report
    }

    // Keep each issue separate through redaction. Use exactly the same
    // sanitized text for the alert, clipboard and exported error summary.
    func alert(sections: [String], output: String, secrets: [String]) -> AlertDiagnostic {
        let duration = elapsed ?? (ProcessInfo.processInfo.systemUptime - uptime)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发构建"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        // Redact each field separately. A multiline name must never consume an
        // adjacent stage, a timing label or a different section of the report.
        let variants = Self.secretVariants(for: secrets)
        func field(_ value: String) -> String { Self.redact(value, variants: variants) }
        var headerLines = [
            "UnfairPlay 诊断报告", "版本  \(version) (\(build))",
            "系统  \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "开始  \(ISO8601DateFormatter().string(from: started))",
            "任务  \(field(title))", "工具  \(field(tool))", "结果  \(field(result))",
            String(format: "总耗时  %.2f 秒", duration)
        ]
        if let exitStatus { headerLines.append("\(signalled ? "终止信号" : "退出码")  \(exitStatus)") }
        headerLines += ["", "阶段耗时"]
        for (index, stage) in stages.enumerated() {
            let end = index + 1 < stages.count ? stages[index + 1].time : duration
            headerLines.append(String(format: "+%.2f 秒  %@  (%.2f 秒)", stage.time, field(stage.name), max(0, end - stage.time)))
        }
        let safeDetail = sections.map(field).joined(separator: "\n\n")
        headerLines += ["", "错误摘要", safeDetail, "", "最近输出（最多 24,000 字符）"]

        let protectedOutput = Self.protectLog(output, variants: variants)
        let sanitizedOutput = Self.sanitizeOutput(protectedOutput).joined(separator: "\n")
        let redactedOutput = field(sanitizedOutput)
        let recentOutput = Self.boundedRecentOutput(redactedOutput, limit: Self.recentOutputLimit)
        let redactedHeader = headerLines.joined(separator: "\n")
        return AlertDiagnostic(detail: sections.joined(separator: "\n\n"), safeDetail: safeDetail,
                               report: redactedHeader + "\n" + recentOutput + "\n")
    }

    private static func sanitizeOutput(_ output: String) -> [String] {
        guard !output.isEmpty else { return [""] }
        let normalized = output
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let rawLines = normalized.components(separatedBy: "\n")
        var sanitized: [String] = []
        var index = 0

        if let leading = consumeLeadingTruncatedJSON(rawLines) {
            sanitized.append(contentsOf: leading.filtered)
            index = leading.consumed
        }

        while index < rawLines.count {
            let line = rawLines[index]
            if let parsed = consumeJSONRecord(rawLines, startLine: index) {
                sanitized.append(contentsOf: parsed.filtered)
                index = parsed.nextLine
            } else if let orphanProperty = consumeOrphanJSONPropertyLine(line) {
                sanitized.append(contentsOf: orphanProperty)
                index += 1
            } else {
                sanitized.append(line)
                index += 1
            }
        }
        return sanitized
    }

    private static func consumeJSONRecord(_ lines: [String], startLine: Int, requireStartAtLineHead: Bool = false) -> (nextLine: Int, filtered: [String])? {
        let line = lines[startLine]
        var cursor = line.startIndex
        while cursor < line.endIndex {
            let ch = line[cursor]
            let leadingPrefix = line[..<cursor]
            if requireStartAtLineHead && !leadingPrefix.allSatisfy(\.isWhitespace) {
                return nil
            }
            let isCandidateObject = ch == "{"
            let isCandidateArray = ch == "[" && leadingPrefix.allSatisfy(\.isWhitespace)
            if isCandidateObject || isCandidateArray {
                let rawPrefix = leadingPrefix.trimmingCharacters(in: .whitespaces)
                let safePrefix = (!rawPrefix.isEmpty && !looksLikeJSONFragmentText(rawPrefix)) ? rawPrefix : nil
                let singleTail = line[cursor...].trimmingCharacters(in: .whitespaces)
                if (singleTail.hasSuffix("}") || singleTail.hasSuffix("]")),
                   let value = try? JSONSerialization.jsonObject(with: Data(singleTail.utf8)),
                   value is [String: Any] || value is [Any] {
                    return (startLine + 1, attachPrefix(safePrefix, to: serializeFiltered(value).map { [$0] } ?? []))
                }
                if let inlineSpans = consumeInlineJSONSpans(in: line, from: cursor) {
                    return (startLine + 1, attachPrefix(safePrefix, to: inlineSpans))
                }
                switch scanMultiLineJSON(lines, startLine: startLine, startIndex: cursor) {
                case .complete(let endLine, let value):
                    return (endLine + 1, attachPrefix(safePrefix, to: serializeFiltered(value).map { [$0] } ?? []))
                case .unclosedAtEOF:
                    var extracted = extractAllowedInlineFields(singleTail).map { [$0] } ?? []
                    if startLine + 1 < lines.count {
                        extracted.append(contentsOf: extractAllowedPartialFields(from: lines[(startLine + 1)...]))
                    }
                    return (lines.count, attachPrefix(safePrefix, to: extracted))
                case .notJSON:
                    if isBrokenInlineJSONStart(singleTail) {
                        let salvaged = extractAllowedInlineFields(singleTail).map { [$0] } ?? []
                        return (startLine + 1, attachPrefix(safePrefix, to: salvaged))
                    }
                    if (singleTail == "{" || singleTail == "["),
                       startLine + 1 < lines.count,
                       looksLikeIndentedJSONFragmentLine(lines[startLine + 1]) {
                        var endFrag = startLine + 1
                        while endFrag < lines.count && looksLikeIndentedJSONFragmentLine(lines[endFrag]) {
                            if consumeJSONRecord(lines, startLine: endFrag, requireStartAtLineHead: true) != nil {
                                break
                            }
                            endFrag += 1
                        }
                        let salvaged = extractAllowedPartialFields(from: lines[(startLine + 1)..<endFrag])
                        return (endFrag, attachPrefix(safePrefix, to: salvaged))
                    }
                }
            }
            cursor = line.index(after: cursor)
        }
        return nil
    }

    private static func attachPrefix(_ prefix: String?, to items: [String]) -> [String] {
        guard let prefix, !prefix.isEmpty else { return items }
        guard let first = items.first else { return [prefix] }
        return [prefix + " " + first] + Array(items.dropFirst())
    }

    private static func isBrokenInlineJSONStart(_ text: String) -> Bool {
        if text.hasPrefix("{\"") { return true }
        if text.hasPrefix("{") && text.contains("\":") { return true }
        if text.hasPrefix("[") {
            let inner = text.dropFirst().trimmingCharacters(in: .whitespaces)
            if inner.hasPrefix("{") || inner.hasPrefix("\"") { return true }
        }
        return false
    }

    private static func looksLikeJSONFragmentText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return false }
        if trimmed.contains("\":") || trimmed.hasPrefix("{") || trimmed.hasPrefix("[") || trimmed.hasSuffix("}") || trimmed.hasSuffix("]") {
            return true
        }
        if trimmed.hasPrefix(",") || trimmed.hasSuffix("\",") {
            return true
        }
        return false
    }

    private static func consumeInlineJSONSpans(in line: String, from firstCandidate: String.Index) -> [String]? {
        var matchedAny = false
        var outputs: [String] = []
        var cursor = firstCandidate
        var plainStart = firstCandidate

        while cursor < line.endIndex {
            let ch = line[cursor]
            if ch == "{" || (ch == "[" && cursor == firstCandidate && line[..<cursor].allSatisfy(\.isWhitespace)),
               let endPos = findBalancedJSONEnd(in: line, from: cursor),
               let value = try? JSONSerialization.jsonObject(with: Data(line[cursor...endPos].utf8)),
               value is [String: Any] || value is [Any] {
                let between = line[plainStart..<cursor].trimmingCharacters(in: .whitespaces)
                if matchedAny && !between.isEmpty {
                    if looksLikeJSONFragmentText(between) {
                        if let salvaged = extractAllowedInlineFields(between) { outputs.append(salvaged) }
                    } else {
                        outputs.append(between)
                    }
                }
                if let filtered = serializeFiltered(value) { outputs.append(filtered) }
                matchedAny = true
                cursor = line.index(after: endPos)
                plainStart = cursor
                continue
            }
            cursor = line.index(after: cursor)
        }

        guard matchedAny else { return nil }
        let trailing = line[plainStart...].trimmingCharacters(in: .whitespaces)
        if !trailing.isEmpty {
            if looksLikeJSONFragmentText(trailing) {
                if let salvaged = extractAllowedInlineFields(trailing) { outputs.append(salvaged) }
            } else {
                outputs.append(trailing)
            }
        }
        return outputs
    }

    private static func findBalancedJSONEnd(in line: String, from start: String.Index) -> String.Index? {
        var stack: [Character] = []
        var inString = false
        var escaped = false
        var pos = start
        while pos < line.endIndex {
            let ch = line[pos]
            if inString {
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { inString = false }
            } else {
                if ch == "\"" { inString = true }
                else if ch == "{" || ch == "[" { stack.append(ch) }
                else if ch == "}" {
                    guard stack.popLast() == "{" else { return nil }
                    if stack.isEmpty { return pos }
                } else if ch == "]" {
                    guard stack.popLast() == "[" else { return nil }
                    if stack.isEmpty { return pos }
                } else if !isAllowedOutsideJSONString(ch) {
                    return nil
                }
            }
            pos = line.index(after: pos)
        }
        return nil
    }

    private static func consumeOrphanJSONPropertyLine(_ line: String) -> [String]? {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        if ["}", "},", "]", "],"].contains(trimmed) {
            return []
        }
        if trimmed.hasPrefix("\"") && trimmed.hasSuffix("\",") && !trimmed.contains("\":") {
            let literal = String(trimmed.dropLast())
            if (try? JSONSerialization.jsonObject(with: Data(("[" + literal + "]").utf8))) != nil {
                return []
            }
        }
        guard trimmed.hasPrefix("\""), trimmed.contains("\":") else { return nil }
        if trimmed.hasSuffix(",") { trimmed.removeLast() }
        let candidate = "{" + trimmed + "}"
        guard let dict = (try? JSONSerialization.jsonObject(with: Data(candidate.utf8))) as? [String: Any],
              dict.count == 1 else {
            if let salvaged = extractAllowedInlineFields(trimmed) { return [salvaged] }
            return []
        }
        return serializeFiltered(dict).map { [$0] } ?? []
    }

    private enum MultiLineScanResult {
        case complete(endLine: Int, value: Any)
        case unclosedAtEOF
        case notJSON
    }

    private static func scanMultiLineJSON(_ lines: [String], startLine: Int, startIndex: String.Index) -> MultiLineScanResult {
        var stack: [Character] = []
        var inString = false
        var escaped = false

        for lineIndex in startLine..<lines.count {
            let current = lines[lineIndex]
            var pos = lineIndex == startLine ? startIndex : current.startIndex
            while pos < current.endIndex {
                let ch = current[pos]
                if inString {
                    if escaped {
                        escaped = false
                    } else if ch == "\\" {
                        escaped = true
                    } else if ch == "\"" {
                        inString = false
                    }
                } else {
                    if ch == "\"" {
                        inString = true
                    } else if ch == "{" || ch == "[" {
                        stack.append(ch)
                    } else if ch == "}" {
                        guard stack.popLast() == "{" else { return .notJSON }
                        if stack.isEmpty {
                            let trailing = current[current.index(after: pos)...]
                            guard trailing.allSatisfy(\.isWhitespace) else { return .notJSON }
                            return parseMultiLineSlice(lines, startLine: startLine, startIndex: startIndex, endLine: lineIndex, endPos: pos)
                        }
                    } else if ch == "]" {
                        guard stack.popLast() == "[" else { return .notJSON }
                        if stack.isEmpty {
                            let trailing = current[current.index(after: pos)...]
                            guard trailing.allSatisfy(\.isWhitespace) else { return .notJSON }
                            return parseMultiLineSlice(lines, startLine: startLine, startIndex: startIndex, endLine: lineIndex, endPos: pos)
                        }
                    } else if !isAllowedOutsideJSONString(ch) {
                        return .notJSON
                    }
                }
                pos = current.index(after: pos)
            }
            if inString {
                return .notJSON
            }
        }
        return stack.isEmpty ? .notJSON : .unclosedAtEOF
    }

    private static func parseMultiLineSlice(_ lines: [String], startLine: Int, startIndex: String.Index, endLine: Int, endPos: String.Index) -> MultiLineScanResult {
        var chunks: [String] = []
        chunks.reserveCapacity(endLine - startLine + 1)
        for i in startLine...endLine {
            if i == startLine && i == endLine {
                chunks.append(String(lines[i][startIndex...endPos]))
            } else if i == startLine {
                chunks.append(String(lines[i][startIndex...]))
            } else if i == endLine {
                chunks.append(String(lines[i][...endPos]))
            } else {
                chunks.append(lines[i])
            }
        }
        let combined = chunks.joined(separator: "\n")
        guard let value = try? JSONSerialization.jsonObject(with: Data(combined.utf8)),
              value is [String: Any] || value is [Any] else {
            return .notJSON
        }
        return .complete(endLine: endLine, value: value)
    }

    private static func isAllowedOutsideJSONString(_ ch: Character) -> Bool {
        if ch.isWhitespace { return true }
        switch ch {
        case ":", ",", "-", "+", ".", "0"..."9", "t", "r", "u", "e", "f", "a", "l", "s", "n", "E":
            return true
        default:
            return false
        }
    }

    private static func consumeLeadingTruncatedJSON(_ lines: [String]) -> (consumed: Int, filtered: [String])? {
        guard let first = lines.first, !first.isEmpty else { return nil }
        let firstTrimmed = first.trimmingCharacters(in: .whitespaces)
        if (firstTrimmed.hasPrefix("{") || firstTrimmed.hasPrefix("[")),
           consumeJSONRecord(lines, startLine: 0, requireStartAtLineHead: true) != nil {
            return nil
        }

        if !firstTrimmed.hasPrefix("{") && !firstTrimmed.hasPrefix("[") &&
           (firstTrimmed.hasSuffix("}") || firstTrimmed.hasSuffix("]")) {
            var pos = firstTrimmed.startIndex
            while pos < firstTrimmed.endIndex {
                if firstTrimmed[pos] == "\"" {
                    let prevIndex = pos > firstTrimmed.startIndex ? firstTrimmed.index(before: pos) : nil
                    let prev = prevIndex.map { firstTrimmed[$0] }
                    if prev == nil || prev == "," || prev == "{" || prev?.isWhitespace == true {
                        let candidate = "{" + String(firstTrimmed[pos...])
                        if let dict = (try? JSONSerialization.jsonObject(with: Data(candidate.utf8))) as? [String: Any] {
                            var merged: [String: Any] = [:]
                            if let headFiltered = extractAllowedInlineDict(String(firstTrimmed[..<pos])) {
                                for (k, v) in headFiltered { merged[k] = v }
                            }
                            if let tailFiltered = filterJSON(dict) as? [String: Any] {
                                for (k, v) in tailFiltered { merged[k] = v }
                            }
                            return (1, serializeFiltered(merged).map { [$0] } ?? [])
                        }
                    }
                }
                pos = firstTrimmed.index(after: pos)
            }
            if looksLikeTruncatedSingleLineJSONTail(firstTrimmed) {
                return (1, extractAllowedInlineFields(firstTrimmed).map { [$0] } ?? [])
            }
        }

        let scanLimit = min(lines.count, 2048)
        var depth = 0
        var minDepth = 0
        var deepestCloseLine: Int?
        for lineIndex in 0..<scanLimit {
            let current = lines[lineIndex]
            guard looksLikeIndentedJSONFragmentLine(current) else { break }
            var inString = false
            var escaped = false
            for ch in current {
                if inString {
                    if escaped { escaped = false }
                    else if ch == "\\" { escaped = true }
                    else if ch == "\"" { inString = false }
                } else {
                    if ch == "\"" { inString = true }
                    else if ch == "{" || ch == "[" { depth += 1 }
                    else if ch == "}" || ch == "]" {
                        depth -= 1
                        if depth < minDepth {
                            minDepth = depth
                            deepestCloseLine = lineIndex
                        }
                    }
                }
            }
        }
        if let endLine = deepestCloseLine {
            for propLine in 0...endLine {
                let propTrimmed = lines[propLine].trimmingCharacters(in: .whitespaces)
                if propTrimmed.hasPrefix("\"") {
                    let candidate = "{\n" + lines[propLine...endLine].joined(separator: "\n")
                    if let dict = (try? JSONSerialization.jsonObject(with: Data(candidate.utf8))) as? [String: Any] {
                        var kept = extractAllowedPartialFields(from: lines[0..<propLine])
                        if let tail = serializeFiltered(dict) { kept.append(tail) }
                        return (endLine + 1, kept)
                    }
                }
            }
            return (endLine + 1, extractAllowedPartialFields(from: lines[0...endLine]))
        }
        return nil
    }

    private static func extractAllowedInlineDict(_ text: String) -> [String: Any]? {
        var found: [String: Any] = [:]
        for field in allowedFields {
            let needle = "\"\(field)\""
            var searchRange = text.startIndex..<text.endIndex
            while let keyRange = text.range(of: needle, range: searchRange) {
                searchRange = keyRange.upperBound..<text.endIndex
                var cursor = keyRange.upperBound
                while cursor < text.endIndex && text[cursor].isWhitespace { cursor = text.index(after: cursor) }
                guard cursor < text.endIndex, text[cursor] == ":" else { continue }
                cursor = text.index(after: cursor)
                while cursor < text.endIndex && text[cursor].isWhitespace { cursor = text.index(after: cursor) }
                guard cursor < text.endIndex, let valueEnd = scanJSONPrimitiveEnd(in: text, from: cursor) else { continue }
                let snippet = "{\(needle):\(text[cursor..<valueEnd])}"
                if let dict = (try? JSONSerialization.jsonObject(with: Data(snippet.utf8))) as? [String: Any],
                   let val = dict[field],
                   val is String || val is NSNumber || val is NSNull {
                    found[field] = val
                }
            }
        }
        return found.isEmpty ? nil : found
    }

    private static func extractAllowedInlineFields(_ text: String) -> String? {
        guard let dict = extractAllowedInlineDict(text) else { return nil }
        return serializeFiltered(dict)
    }

    private static func scanJSONPrimitiveEnd(in text: String, from start: String.Index) -> String.Index? {
        let first = text[start]
        if first == "\"" {
            var escaped = false
            var pos = text.index(after: start)
            while pos < text.endIndex {
                let ch = text[pos]
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { return text.index(after: pos) }
                pos = text.index(after: pos)
            }
            return nil
        }
        var pos = start
        while pos < text.endIndex {
            let ch = text[pos]
            if ch == "," || ch == "}" || ch == "]" || ch.isWhitespace { break }
            pos = text.index(after: pos)
        }
        return pos > start ? pos : nil
    }

    private static func looksLikeTruncatedSingleLineJSONTail(_ text: String) -> Bool {
        guard !text.contains("{") else { return false }
        if text.hasSuffix("\"}") || text.hasSuffix("\"]") {
            var unescapedQuotes = 0
            var escaped = false
            for ch in text {
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { unescapedQuotes += 1 }
            }
            if unescapedQuotes % 2 == 1 { return true }
        }
        if text.contains("\":") && (text.hasSuffix("}") || text.hasSuffix("]")) {
            return true
        }
        return false
    }

    private static func looksLikeIndentedJSONFragmentLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return false }
        if ["}", "},", "]", "],", "{", "["].contains(trimmed) { return true }
        if trimmed.contains("\":") { return true }
        if trimmed.hasSuffix("\",") || trimmed.hasSuffix("\"") { return true }
        return trimmed.allSatisfy { isAllowedOutsideJSONString($0) || $0 == "{" || $0 == "}" || $0 == "[" || $0 == "]" }
    }

    private static func extractAllowedPartialFields(from slice: ArraySlice<String>) -> [String] {
        var extracted: [String: Any] = [:]
        for line in slice {
            var trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("\"") else { continue }
            if trimmed.hasSuffix(",") { trimmed.removeLast() }
            let candidate = "{" + trimmed + "}"
            if let dict = (try? JSONSerialization.jsonObject(with: Data(candidate.utf8))) as? [String: Any] {
                for (key, value) in dict where allowedFields.contains(key) {
                    if value is String || value is NSNumber || value is NSNull {
                        extracted[key] = value
                    }
                }
            }
        }
        guard !extracted.isEmpty, let serialized = serializeFiltered(extracted) else { return [] }
        return [serialized]
    }

    private static func filterJSON(_ value: Any) -> Any? {
        if let dict = value as? [String: Any] {
            var filtered: [String: Any] = [:]
            for (key, item) in dict where allowedFields.contains(key) {
                if item is String || item is NSNumber || item is NSNull {
                    filtered[key] = item
                } else if let nested = filterJSON(item) {
                    filtered[key] = nested
                }
            }
            return filtered.isEmpty ? nil : filtered
        }
        if let array = value as? [Any] {
            let items = array.compactMap(filterJSON)
            return items.isEmpty ? nil : items
        }
        return nil
    }

    private static func serializeFiltered(_ value: Any) -> String? {
        guard let filtered = filterJSON(value),
              JSONSerialization.isValidJSONObject(filtered),
              let bytes = try? JSONSerialization.data(withJSONObject: filtered, options: [.sortedKeys, .withoutEscapingSlashes]),
              let text = String(data: bytes, encoding: .utf8) else {
            return nil
        }
        return text
    }

    private static func boundedRecentOutput(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let lines = text.components(separatedBy: "\n")
        var kept: [String] = []
        var total = 0
        for line in lines.reversed() {
            let separator = kept.isEmpty ? 0 : 1
            if total + separator + line.count <= limit {
                kept.append(line)
                total += separator + line.count
            } else {
                if kept.isEmpty {
                    return String(line.suffix(limit))
                }
                break
            }
        }
        return kept.reversed().joined(separator: "\n")
    }

    // Compute once per report, not once per stage or JSON field.
    private struct Secrets {
        var exact = [String]()
        var names = [String]()
        var literals = [String]()
    }

    private static func secretVariants(for secrets: [String]) -> Secrets {
        var variants = Set<String>()
        for secret in secrets where !secret.isEmpty {
            variants.insert(secret)
            // Recent output normalizes line endings before JSON filtering.
            if secret.contains("\r") || secret.contains("\r\n") {
                variants.insert(secret.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n"))
            }
            if let encoded = try? JSONSerialization.data(withJSONObject: [secret], options: [.withoutEscapingSlashes]),
               let text = String(data: encoded, encoding: .utf8),
               text.count >= 4 {
                let inner = String(text.dropFirst(2).dropLast(2))
                if !inner.isEmpty {
                    variants.insert(inner)
                    variants.insert(inner.replacingOccurrences(of: "/", with: #"\/"#))
                }
            }
        }
        var plan = Secrets()
        for value in variants.sorted(by: { $0.count > $1.count }) {
            if containsIPA(value) {
                plan.names.append(value)
            } else if value.allSatisfy({ $0.isLetter || $0.isNumber }) {
                plan.literals.append(value)
            } else { plan.exact.append(value) }
        }
        return plan
    }

    private static func decodePrintableASCIIUnicodeEscapes(_ text: String) -> String {
        guard text.contains("\\u00") || text.contains("\\U00") else { return text }
        var output = ""
        output.reserveCapacity(text.count)
        var cursor = text.startIndex
        while cursor < text.endIndex {
            if text[cursor] == "\\",
               let uPos = text.index(cursor, offsetBy: 1, limitedBy: text.endIndex),
               uPos < text.endIndex, (text[uPos] == "u" || text[uPos] == "U"),
               let hexEnd = text.index(cursor, offsetBy: 6, limitedBy: text.endIndex) {
                let hex = text[text.index(cursor, offsetBy: 2)..<hexEnd]
                if hex.count == 4, let code = UInt8(hex, radix: 16), code >= 0x20 && code <= 0x7E {
                    if code == 0x22 {
                        output += #"\""#
                    } else if code == 0x5C {
                        output += #"\\"#
                    } else {
                        output.append(Character(UnicodeScalar(code)))
                    }
                    cursor = hexEnd
                    continue
                }
            }
            output.append(text[cursor])
            cursor = text.index(after: cursor)
        }
        return output
    }

    static func safeDetail(_ text: String, secrets: [String] = []) -> String {
        redact(text, variants: secretVariants(for: secrets))
    }

    private static let pathLabel = "[本地路径]"

    // Remove exact names (longest first) before interpreting any JSON or
    // header syntax. Keep only the extension so that an unregistered longer
    // name ending in a registered name is still masked as one file, including
    // across line breaks. maskIPANames turns the remaining suffix into [文件].
    private static func protectFileNames(_ text: String, variants: Secrets) -> String {
        guard !variants.names.isEmpty, containsIPA(text) else { return text }
        var value = text
        for name in variants.names where value.range(of: name) != nil {
            let path = name.hasPrefix("/") || name.hasPrefix(#"\/"#)
            value = value.replacingOccurrences(of: name, with: path ? pathLabel : ".ipa")
        }
        return value
    }

    // A bare name such as App {"error":"build.ipa"}.ipa can come from
    // outside a task. Do not split off its stem as a plain-text log prefix.
    // Skip entire balanced records, including quoted braces in real JSON.
    private static func protectLog(_ input: String, variants: Secrets) -> String {
        let text = protectFileNames(input, variants: variants)
        guard containsIPA(text), text.contains("}") || text.contains("]") else { return text }
        var result = ""
        var cursor = text.startIndex, start = cursor
        while cursor < text.endIndex {
            guard text[cursor] == "{" || text[cursor] == "[",
                  let end = findBalancedJSONEnd(in: text, from: cursor) else {
                cursor = text.index(after: cursor)
                continue
            }
            let next = text.index(after: end)
            let trailing = text[next...].prefix { !$0.isNewline && $0 != "{" && $0 != "[" }
            let explicitAction = trailing.range(of: #"(?i)^\s+(?:open|read|write|move|copy|rename|处理|写入|读取)\s+"#,
                                                options: .regularExpression) != nil
            if !explicitAction, containsIPA(String(trailing)), containsIPA(String(text[cursor...end])),
               trailing.hasPrefix(".") || (cursor > text.startIndex && !text[text.index(before: cursor)].isNewline) {
                result += text[start..<cursor]
                start = next
            }
            cursor = next
        }
        guard start != text.startIndex else { return text }
        result += text[start...]
        return result
    }

    // A pre-masked value must still go through the JSON field allowlist.
    private static func referencesFile(_ text: String) -> Bool {
        containsIPA(text) || text.contains(pathLabel)
    }

    private static func containsIPA(_ text: String) -> Bool {
        text.range(of: ".ipa", options: .caseInsensitive) != nil ||
            text.range(of: #"\u002eipa"#, options: .caseInsensitive) != nil
    }

    // Scan balanced objects individually. A bracketed log tag isn't necessarily
    // an array, and adjacent objects on one line are independent records.
    private static func redact(_ input: String, variants: Secrets) -> String {
        let text = protectLog(input, variants: variants)
        func plain(_ value: String) -> String { redactText(value, variants: variants) }
        guard referencesFile(text) else { return plain(text) }
        func clean(_ value: Any) -> Any {
            if let string = value as? String { return plain(string) }
            if let object = value as? [String: Any] { return object.mapValues(clean) }
            if let items = value as? [Any] { return items.map(clean) }
            return value
        }
        func structured(_ line: String) -> String? {
            guard referencesFile(line), line.contains("{") || line.contains("[") else { return nil }
            var cursor = line.startIndex, start = cursor, foundIPA = false
            var result = ""
            while cursor < line.endIndex {
                defer { cursor = line.index(after: cursor) }
                guard line[cursor] == "{" || line[cursor] == "[",
                      let end = findBalancedJSONEnd(in: line, from: cursor),
                      let object = try? JSONSerialization.jsonObject(with: Data(line[cursor...end].utf8)) else { continue }
                foundIPA = foundIPA || referencesFile(String(line[cursor...end]))
                result += plain(String(line[start..<cursor]))
                if let safe = filterJSON(object),
                   let data = try? JSONSerialization.data(withJSONObject: clean(safe), options: [.sortedKeys, .withoutEscapingSlashes]) {
                    result += String(decoding: data, as: UTF8.self)
                } else {
                    result += line[cursor] == "{" ? "{}" : "[]"
                }
                cursor = end
                start = line.index(after: end)
            }
            guard foundIPA else { return nil }
            return result + plain(String(line[start...]))
        }
        // Complete a record at the first line ending in an IPA reference.
        // Lines without a suffix may still be part of a legal multiline name.
        var blocks = [String](), pending = [String]()
        func flush() {
            guard !pending.isEmpty else { return }
            blocks.append(plain(pending.joined(separator: "\n")))
            pending.removeAll(keepingCapacity: true)
        }
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
        // Legacy and independent alerts can arrive as one unstructured
        // summary. Preserve its fixed heading and complete error lines.
        // Blank lines alone cannot delimit issues inside an unknown name.
        let batch = lines.first.map(IPABatchSummary.isHeading) ?? false
        for (index, line) in lines.enumerated() {
            if batch && (index == 0 || (index == 1 && (line == "批次已取消。" || line == "操作已取消。"))) {
                blocks.append(line)
                continue
            }
            if batch && line.isEmpty && pending.count == 1 && batchReasons.contains(pending[0].lowercased()) {
                flush()
            }
            if let record = structured(line) {
                // A bare filename can contain a JSON-looking middle line.
                // Keep the structured record but never emit an unfinished stem.
                if index + 1 < lines.count, containsIPA(lines[index + 1]),
                   !pending.isEmpty {
                    let stem = pending.joined(separator: "\n")
                    let keep = actionPrefix.firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem))?.range.length ?? 0
                    pending = [(stem as NSString).substring(to: keep) + "[文件]"]
                }
                flush()
                blocks.append(record)
            } else {
                pending.append(line)
                if (referencesFile(line) && !hasUnfinishedName(line)) || line.isEmpty && pending.count == 1 ||
                    line.hasPrefix("已移到废纸篓 ") || line.hasPrefix("已移走 ") { flush() }
            }
        }
        flush()
        return blocks.joined(separator: "\n")
    }

    private static let batchReasons: Set<String> = [
        "permission denied", "read failed", "operation not permitted", "no such file or directory",
        "i/o error", "input/output error", "file name too long", "no space left on device",
        "系统错误", "权限不足", "磁盘空间不足", "读取失败", "写入失败", "保存失败", "操作失败"
    ]

    // An unregistered name can resemble a real request header. Never
    // preserve arbitrary text after the extension in a possible header.
    private static let headerWithFile: String = {
        let reasons = batchReasons.map(NSRegularExpression.escapedPattern(for:)).sorted().joined(separator: "|")
        let status = #"(?:：未完成|[ \t]+失败|”已被移走(?:或变化)?|）。)"#
        let cause = #"(?:[：:，,。]?[ \t]*(?:\#(reasons))[ \t]*)"#
        let trash = #"[ \t]+—[ \t]+(?:无访问权限|没有写入权限|文件已变化|文件缺失或磁盘离线|暂时无法读取)(?:，已跳过)?"#
        return #"(?i)\b(?:(?:proxy-)?authorization|(?:set-)?cookie)(?:\\?["'])?[ \t]*[=:][^\r\n]*\.ipa(?![a-z0-9])[^\r\n]*?(?=(?:\#(trash)|\#(status)?\#(cause)?)(?:[\r\n]|$))"#
    }()

    // Treat punctuation, inner quotes, tabs and even blank lines as possible
    // filename data. Only preserve recognized context at a record's start.
    private static let ipaSuffix = try! NSRegularExpression(pattern: #"(?i)\.ipa(?![a-z0-9])"#)
    private static let actionPrefix = try! NSRegularExpression(
        pattern: #"(?i)^(?:[ \t]*(?:(?:系统错误|权限不足|磁盘空间不足|(?:用户提示：)?(?:操作|读取|加载|保存|写入|处理|验证|导出)失败)[ \t]*(?:\r\n|\r|\n))+)?[ \t]*(?:(?:后续失败|归档解密报告仍未完成)[：:][ \t]*)?(?:已写入，当前位置无法确认（保存后目标文件发生变化，请在 Finder 中检查 |已保存的 IPA|IPA 已导出为|文件(?=[“‘"'])|(?:核对原件失败，无法读取|请在 Finder 中检查|(?:正在|无法|尝试再次|尝试)?(?:验证|准备|解密|转换|登记|放弃保存|恢复保存|恢复|写入|清理|处理|复核|保存|文件|从|输入|输出|导出|检查|打开|读取)|open|rename|move|copy|read|write|from)[ \t]+)?[“‘"']?"#
    )
    private static let afterFile = try! NSRegularExpression(
        pattern: #"(?i)^[”’"']?(?:[ \t]*(?:失败|未成功)?[ \t]*(?:[：:](?=已写入，当前位置无法确认)|[,，、；;]|->|→|[\r\n]+|重命名为|更名为|另存为|保存为|and\b|to\b|与|和|到|为)[ \t]*)?"#
    )

    private static func hasUnfinishedName(_ line: String) -> Bool {
        guard let dot = line.range(of: ".ipa", options: [.backwards, .caseInsensitive]) else { return false }
        let tail = String(line[dot.upperBound...])
        if tail.contains("请在 Finder 中检查 ") { return true }
        return tail.range(of: #"(?i)^[”’"']?[ \t]*(?:->|→|重命名为|更名为|另存为|保存为|and\b|to\b|与|和|到)"#,
                          options: .regularExpression) != nil
    }

    private static func maskIPANames(_ text: String) -> String {
        guard text.range(of: ".ipa", options: .caseInsensitive) != nil else { return text }
        let source = text as NSString
        let suffixes = ipaSuffix.matches(in: text, range: NSRange(location: 0, length: source.length))
        var result = "", previousEnd = 0
        for suffix in suffixes {
            let before = source.substring(with: NSRange(location: previousEnd, length: suffix.range.location - previousEnd))
            let join = previousEnd == 0 ? 0 : (afterFile.firstMatch(in: before, range: NSRange(before.startIndex..., in: before))?.range.length ?? 0)
            let label = (before as NSString).substring(from: join)
            let keep = actionPrefix.firstMatch(in: label, range: NSRange(label.startIndex..., in: label))?.range.length ?? 0
            result += (before as NSString).substring(to: join + keep) + "[文件]"
            previousEnd = NSMaxRange(suffix.range)
        }
        return result + source.substring(from: previousEnd)
    }

    private static func redactText(_ text: String, variants: Secrets) -> String {
        guard !text.isEmpty else { return "" }
        // Decoding a JSON string can reveal a name that was escaped in the record.
        var result = decodePrintableASCIIUnicodeEscapes(protectFileNames(text, variants: variants))
        // A short account name such as "Users" must not split a path, header or URL
        // before the structured redactors have seen it.
        for secret in variants.exact {
            result = result.replacingOccurrences(of: secret, with: "[已隐藏]")
        }
        // Normalize JSON-escaped separators after replacing exact secret variants.
        result = result.replacingOccurrences(of: #"\\+/"#, with: "/", options: .regularExpression)
        let replacements = [
            (headerWithFile, ".ipa"),
            // A header may contain spaces, quotes and multiple semicolon-separated values.
            (#"(?i)\b((?:proxy-)?authorization|(?:set-)?cookie)(?:\\?["'])?[ \t]*[=:][^\r\n]*"#, "$1=[已隐藏]"),
            (#"(?i)https?://(updates\.cdn-apple\.com|itunes\.apple\.com|api\.github\.com)(?=[/?#\s]|$)[^\s\"'<>\\]*"#, "$1"),
            (#"(?i)https?://[^\s\"'<>\\]+"#, "[URL]"),
            // A quoted filename can include a literal line break. Catch a following
            // path component before processing ordinary one-line diagnostics.
            (#"(?i)(?:file://)?(?:/Users|~|/Volumes|/private|/var|/tmp|/opt)/[^\r\n]*(?:[\r\n]+(?=[^{}\r\n]*(?:/|\.(?:ipa|bin|json|plist|zip|log|txt)\b))[^\r\n]*)+"#, "[本地路径]"),
            // A colon (including a full-width colon) can be part of the name. Keep only
            // known error suffixes at the end of the line, never the rest of a path.
            (#"(?i)(?:file://)?(?:/Users|~|/Volumes|/private|/var|/tmp|/opt)/[^\r\n]*?(?=:[ \t]+(?:I/O error|read failed|permission denied|operation not permitted|no such file or directory|input/output error|file name too long|no space left on device)[ \t]*(?:[\r\n]|$)|[\r\n]|$)"#, "[本地路径]"),
        ]
        for (pattern, replacement) in replacements {
            result = result.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        // Mask the whole basename before a token, email or shorter registered
        // suffix could consume its extension and leave the stem in plain text.
        result = maskIPANames(result)
        let identifiers = [
            (#"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#, "[邮箱]"),
            (#"(?i)(password|passphrase|passwordtoken|token|authorization|cookie|verificationcode|dsid|appleid|apple_id)(?:\\\"|\"|')?\s*[=:]\s*(?:\\\"(?:\\\\\\\"|\\\\|\\[^\"\\]|[^\"\\])*\\\"|\"(?:\\.|[^\"\\])*\"|'[^']*'|[^\s,;\"'\\}]+)"#, "$1=[已隐藏]"),
            // Redact modern 25-char (8-16 hex) and classic 40-char hex iOS device UDIDs (avoiding 64-char SHA-256 digests).
            (#"(?<![0-9A-Fa-f])[0-9A-Fa-f]{8}-[0-9A-Fa-f]{16}(?![0-9A-Fa-f])"#, "[设备标识]"),
            (#"(?<![0-9A-Fa-f\-])[0-9A-Fa-f]{40}(?![0-9A-Fa-f\-])"#, "[设备标识]"),
            // International prefixes and grouped mobile numbers, without joining
            // unrelated lines, dates or uninterrupted hexadecimal digests.
            (#"(?<![0-9A-Fa-f])(?:\+[0-9]{1,3}[ \t\u00a0\u202f-]*)?(?:\([0-9]{2,4}\)|[0-9]{2,4})[ \t\u00a0\u202f-]+[0-9]{3,4}[ \t\u00a0\u202f-]+[0-9]{4}(?![0-9A-Fa-f])"#, "[编号]"),
            // Do not match digit runs embedded inside hexadecimal digests such as 64-char SHA-256 hashes.
            (#"(?<![0-9A-Fa-f])\+?[0-9]{10,15}(?![0-9A-Fa-f])"#, "[编号]")
        ]
        for (pattern, replacement) in identifiers {
            result = result.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        for secret in variants.literals {
            result = result.replacingOccurrences(of: secret, with: "[已隐藏]")
        }
        return result
    }
}
