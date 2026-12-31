import AppKit
import SwiftUI
import os

extension InteractionRegression {
    // Build 91 retest A (8 filenames), B (5 summaries), C (3 × 2 × 2).
    // Reuse the mounted workspace with its own defaults and simulated moves.
    static func checkReview92() throws {
        try withWorkspace { v, root, _, _ in try checkBatchMessages(v, root) }
        for page in [Page.decrypt, .device, .download] {
            for single in [true, false] {
                try checkTrashMessages(page, single: single)
            }
            for method in [ImportMethod.drop, .picker] {
                for scenario in [ReturnKind.original, .replacement, .single, .partial, .pending, .gone] {
                    try checkReturnedFile(page, method: method, scenario: scenario)
                }
            }
            try checkReturnedFile(page, method: .library, scenario: .original)
            try checkReturnedFile(page, method: .library, scenario: .partial)
        }
    }

    private static func summary(_ alert: AlertDiagnostic) -> String {
        let sections = alert.report.components(separatedBy: "\n错误摘要\n")
        precondition(sections.count == 2)
        let parts = sections[1].components(separatedBy: "\n\n最近输出")
        precondition(parts.count == 2 && parts[0] == alert.safeDetail)
        return parts[0]
    }

    private static func checkBatchMessages(_ v: ContentView, _ root: URL) throws {
        let files = [try sample(root, "A"), try sample(root, "B")]
        let output = root.appendingPathComponent("A.decrypted.ipa")
        let errors = ["permission denied", "read failed"]
        let issues = zip(files, errors).map { file, error in
            Core.operationError(title: file.lastPathComponent, hint: nil, output: "error: " + error)
        }
        let two = "已通过验证 0/2 份 IPA。\n\n" + issues.joined(separator: "\n\n")
        let cancelled = "已保存 1/3 份 IPA。\n批次已取消。\n\nA.ipa：未保存（磁盘已满）。"
        let unverified = "已保存 1/2 份 IPA。\n\nA.ipa：已写入，当前位置无法确认（保存后目标文件发生变化，请在 Finder 中检查 A.decrypted.ipa）。"
        let other = "已保存 1/3 份 a775 永久签名 IPA。\n操作已取消。\n\nB.ipa：临时目录清理失败。"
        let simple = "open A.ipa: permission denied\nopen B.ipa: read failed"
        let examples: [(IPABatchSummary, Int, Int, Bool, [String], String)] = [
            (.verification, 0, 2, false, issues, two),
            (.save, 1, 3, true, ["A.ipa：未保存（磁盘已满）。"], cancelled),
            (.export("a775"), 1, 3, true, ["B.ipa：临时目录清理失败。"], other)
        ]
        for (category, count, total, stop, items, message) in examples {
            v.showBatchIssues(category, completed: count, total: total, cancelled: stop, issues: items)
            let alert = v.diagnosticAlert!
            let expected = files.reduce(message) { $0.replacingOccurrences(of: $1.lastPathComponent, with: "[文件]") }
            precondition(alert.detail == message && summary(alert) == expected)
            v.alertText = nil
        }
        let unusual = ["A.ipa：未完成\n\n本机提示\n\n临时目录只读，请选另一个位置。",
                       "恢复保存 B.ipa 失败，目标卷已断开。"]
        for kind in [IPABatchSummary.verification, .save, .export("a775"), .export("c1f2")] {
            v.showBatchIssues(kind, completed: 1, total: 3, cancelled: true, issues: unusual)
            let expected = "[文件]：未完成\n\n本机提示\n\n临时目录只读，请选另一个位置。\n\n恢复保存 [文件] 失败，目标卷已断开。"
            precondition(summary(v.diagnosticAlert!).hasSuffix(expected))
            v.alertText = nil
        }
        let four = IPABatchSummary.export("c1f2").sections(
            completed: 1, total: 7, cancelled: true, issues: issues + issues + issues).joined(separator: "\n\n")
        precondition(four.hasSuffix("另有 2 条问题。") && four.components(separatedBy: errors[0]).count == 3)
        let cases = [
            ("two-errors", two),
            ("four-with-cancellation", four),
            ("cancelled", cancelled),
            ("verify-output", unverified),
            ("other-summary", other),
            ("plain-lines-control", simple),
            ("other-channel", other.replacingOccurrences(of: "a775", with: "c1f2")),
            ("more-errors", two + "\n\n另有 3 条问题。"),
            ("partial", "已保存 1/2 份 IPA。\n\nA.ipa：权限不足\n\nB.ipa：文件已被移走。")
        ]
        for (label, message) in cases {
            let id = v.runner.beginBatch("本地核对", tool: "文件操作", files: files)!
            v.runner.protectDiagnosticFile(output)
            v.runner.recordBatchFailure("处理 A.ipa 失败", detail: errors[0])
            v.runner.finishBatch(id)
            let expected = (files + [output]).reduce(message) {
                $0.replacingOccurrences(of: $1.lastPathComponent, with: "[文件]")
            }
            for sep in ["\n", "\r", "\r\n"] {
                let raw = message.replacingOccurrences(of: "\n", with: sep)
                v.taskAlertText = raw
                let alert = v.diagnosticAlert!
                precondition(alert.detail == raw && summary(alert) == expected, label + " task: " + alert.safeDetail)
                v.alertText = nil
                let independent = AlertDiagnostic.independent(raw)
                precondition(independent.detail == raw && summary(independent) == expected, label + " fallback: " + independent.safeDetail)
            }
            print("PASS  Batch summary \(label) preserves counts, reasons and separators in copy and export")
        }
    }

    private static func startTrash(_ v: ContentView, _ files: [URL], page: Page, single: Bool) {
        let pair = selection(files)
        let first = files[0]
        let history = files.map { DownloadedIPA(url: $0, appName: "Test", stamp: pair.stamps[$0]) }
        if page == .download {
            precondition(v.store.updateDownloads { $0 = history })
            v.refreshIPAReferences()
            until("verified downloads") { v.verifiedDownloads.map(\.url) == files }
        } else {
            v.store.setManualIPAs(files)
        }
        v.visibleDecryptFiles = Set(files)
        v.selectedIPAs = pair
        if page == .device {
            v.deviceObservedFiles = Dictionary(uniqueKeysWithValues: files.map { ($0, IPAFileFact.read($0)) })
            if single { v.deviceSelection = DeviceIPASelection(url: first, stamp: pair.stamps[first]!) }
            else { v.deviceLibrary.batch = pair }
        }
        pump(0.04)
        if page == .download {
            v.showDownloads = true
            v.confirmTrashDownloads(only: single ? history[0] : nil)
        } else if single { v.trashSingleIPA(first, displayedStamp: pair.stamps[first]) }
        else if page == .device { v.requestIPATrash(.device(pair)) }
        else { v.trashSelectedIPAs() }
        until("trash preview") { v.trashRequest != nil }
        let request = v.trashRequest!
        precondition(request.items.map(\.url) == files)
        v.performConfirmedTrash(request)
    }

    private static func checkTrashMessages(_ page: Page, single: Bool) throws {
        let cases = [" Release", " Cookie=Demo", " Authorization=Demo", #" {"error":"test.ipa"}"#,
                     #" ["sample.ipa"]"#, " token=Demo", "测试\n换行", " 1.0"]
        for (index, suffix) in cases.enumerated() {
            try withWorkspace(page: page, move: { _ in throw DeskError("没有写入权限") }) { v, root, _, _ in
                let token = "项目代号Alpha"
                let a = try sample(root, token + suffix)
                let files = single ? [a] : [a, try sample(root, "另一个文件")]
                startTrash(v, files, page: page, single: single)
                until("failed move") { !v.runner.busy && v.diagnosticAlert != nil }
                let alert = v.diagnosticAlert!
                precondition(alert.detail.contains(token) && alert.detail.contains("没有写入权限"))
                let recent = alert.report.components(separatedBy: "最近输出（最多 24,000 字符）\n").last!
                for text in [summary(alert), recent] {
                    precondition(text.components(separatedBy: "[文件] — 没有写入权限").count == files.count + 1, text)
                    precondition(text.contains("未移走 \(files.count) 份"))
                }
                precondition(!alert.report.contains(token) && !alert.report.contains("另一个文件"))
                precondition(files.allSatisfy { IPAFileFact.readable($0).stamp != nil })
                print("PASS  \(page.rawValue) \(single ? "single" : "batch") trash diagnostic filename \(index + 1) of \(cases.count)")
            }
        }
    }

    private enum ImportMethod { case drop, picker, library }
    private enum ReturnKind { case original, replacement, single, partial, pending, gone }

    private static func checkReturnedFile(_ page: Page, method: ImportMethod, scenario: ReturnKind) throws {
        let gate = DispatchSemaphore(value: 0)
        let waiting = OSAllocatedUnfairLock(initialState: false)
        let single = scenario == .single
        let label = "\(page.rawValue), \(method), \(scenario)"
        try withWorkspace(page: page, move: { url in
            let first = url.lastPathComponent == "A.ipa"
            let spot = url.deletingLastPathComponent().appendingPathComponent("moved-" + url.lastPathComponent)
            if first { try FileManager.default.moveItem(at: url, to: spot) }
            if single || !first {
                waiting.withLock { $0 = true }
                guard gate.wait(timeout: .now() + 12) == .success else { throw DeskError("move timed out") }
                if scenario == .partial { throw DeskError("B refused") }
                if !first { try FileManager.default.moveItem(at: url, to: spot) }
            }
        }) { v, root, _, prefs in
            let a = try sample(root, "A")
            let b = try sample(root, "B")
            let old = IPAFileFact.read(a).stamp!
            let spot = root.appendingPathComponent("moved-A.ipa")
            startTrash(v, single ? [a] : [a, b], page: page, single: single)
            until("waiting \(label)") { waiting.withLock { $0 } && v.runner.busy }
            if page != .decrypt { v.page = .decrypt; pump() }
            v.refreshIPAReferences()
            until("file gone \(label)") { v.selectedIPAs.stamps[a] == nil }
            v.noticeText = nil
            if scenario == .replacement { try Data("Replacement".utf8).write(to: a) }
            else if scenario != .pending { try FileManager.default.moveItem(at: spot, to: a) }
            // In the pending control, B is imported before its own move.
            let file = scenario == .pending ? b : a
            let fresh = IPAFileFact.readable(file).stamp!
            if file == a { precondition((fresh.inode == old.inode) == (scenario != .replacement)) }
            if method == .library {
                v.selectedIPAs = IPASelection()
                let ticket = v.imports.begin()
                v.imports.keepInLibraryOnly()
                v.addInputIPAs([file], ticket: ticket)
            } else if method == .drop { precondition(v.acceptDroppedFiles([NSItemProvider(object: file as NSURL)])) }
            else { v.addInputIPAs([file]) }
            until("readded \(label)") { !v.imports.pending && (method == .library || v.selectedIPAs.stamps[file]?.matchesIPA(fresh) == true) }
            if scenario != .pending {
                until("visible \(label)") { v.manuallyAddedIPAs.contains(a) && v.ipaLibraryFiles.contains(a) }
                v.deviceSelection = DeviceIPASelection(url: a, stamp: fresh)
                v.deviceLibrary.batch = selection([a])
                v.deviceObservedFiles[a] = .regular(fresh)
            }
            if scenario == .gone { try FileManager.default.moveItem(at: a, to: spot) }
            gate.signal()
            until("finish \(label)") { !v.runner.busy && v.movingIPAStamps.isEmpty }
            pump()
            let keep = scenario != .pending && scenario != .gone
            let stored = prefs.stringArray(forKey: "importedIPAPaths") ?? []
            precondition(stored.filter { $0 == a.path }.count == (keep ? 1 : 0), label)
            precondition(v.ipaLibraryFiles.contains(a) == keep && v.inputIPAs.contains(a) == (keep && method != .library), label)
            precondition((v.deviceSelection?.url == a) == keep && (v.deviceLibrary.batch?.files.contains(a) == true) == keep, label)
            precondition((v.deviceObservedFiles[a]?.stamp == fresh) == keep, label)
            if keep { precondition(IPAFileFact.read(a).stamp == fresh && v.manuallyAddedIPAs.contains(a)) }
            else { precondition(IPAFileFact.read(a) == .missing) }
            if scenario == .partial {
                precondition(v.diagnosticAlert?.safeDetail.contains("B refused") == true && IPAFileFact.read(b).stamp != nil)
                precondition(v.ipaLibraryFiles.contains(b))
            } else if !single {
                precondition(v.diagnosticAlert == nil && IPAFileFact.read(b) == .missing)
                precondition(!v.inputIPAs.contains(b) && !v.ipaLibraryFiles.contains(b) && !stored.contains(b.path))
            }
            print("PASS  Re-import after trash \(label)")
        }
    }
}
