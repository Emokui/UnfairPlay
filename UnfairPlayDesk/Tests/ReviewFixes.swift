import Combine
import CryptoKit
import Darwin
import Foundation
import os

extension DesktopRegression {
    @MainActor static func reviewFixes(root: URL) async throws {
        try Core.privateDirectory(root)
        try saveRecovery(root)
        try jobIsolation(root)
        try await historyIntegrity(root)
        verifyAccountAndVersionChoices()
        pendingFileRequests()
        diagnosticFilenames()
        try await verifyDiagnosticBoundaries(root: root)
        try verifyFilenameFragments()
        try verifyDiagnosticRecords()
        try await diagnosticCombinations(root)
        try await catalogFallback()
        try await lookupRetry()
        permasignModelResolution(root)
        try await deviceIPALibrary(root.appendingPathComponent("device-library"))
        try accountDeletionWithDamagedReports(root.appendingPathComponent("account-deletion-reports"))
        try deviceIdentifierPrivacyAndMigration(root.appendingPathComponent("device-privacy"))
        try parentDirectoryIdentityPinning(root.appendingPathComponent("parent-identity"))
        try workDirectorySaveRejection(root.appendingPathComponent("work-dir-rejection"))
        try await batchSaveConflictRecovery(root.appendingPathComponent("batch-save-recovery"))
        try diagnosticExportPermissionsAndSnapshot(root.appendingPathComponent("diagnostic-export"))
        try await usbmuxReconnectClearsOfflineWiFiDevice()
        try accountDeletionDeepPreflightAndResume(root.appendingPathComponent("account-deep-preflight"))
        try await batchRecoveryReportArchiveAndVerification(root.appendingPathComponent("batch-report-archive"))
        try scopedTemporaryCleanupOnDirectoryRename(root.appendingPathComponent("scoped-temp-rename"))
        try await usbmuxHandshakeConfirmationAndDegradedState()
        try multiInstanceDeviceSyncHistoryMergeAndClear(root.appendingPathComponent("multi-scanner-sync"))
        try revokingRelaunchAndACLDeletionPreflight(root.appendingPathComponent("revoking-acl-preflight"))
        try await offlineBatchStagePreservationAndMissingOrReplacedDetection(root.appendingPathComponent("offline-stage-recovery"))
        try await pendingReportPersistenceCrossVolumeOwnershipAndSourceVerification(root.appendingPathComponent("pending-report-cross-owner"))
        try await deviceHistoryLockFailClosedContentionAndStagingWarning(root.appendingPathComponent("device-lock-and-staging-warn"))
        try await usbmuxDegradedStickyAcrossUSBChangeAndStrictHandshakeBudget()
        try await remountDeviceChangeAndPreSaveCompletionDurability(root.appendingPathComponent("remount-and-presave"))
        try await restartExportInputProtectionReportArchivingUnscopedAndCrossVolumeRecovery(root.appendingPathComponent("restart-export-and-cross"))
        try pendingReportsDualLockHonestyParallelIdempotencyRelocationAndSelectiveDiscard(root.appendingPathComponent("pending-reports-edge-cases"))
    }

    @MainActor private static func pendingFileRequests() {
        // Both completion orders, including the same kind of operation twice.
        let kinds: [FileActionRequests.Kind] = [.singleTrash, .batchTrash(.device(IPASelection())),
                                               .batchTrash(.decrypt(IPASelection())), .download, .device, .report]
        for first in kinds {
            for second in kinds {
                for newestFirst in [true, false] {
                    var requests = FileActionRequests()
                    var cancellations = 0
                    let a = requests.begin(first) { cancellations += 1 }
                    let b = requests.begin(second)
                    precondition(cancellations == 1)
                    if newestFirst {
                        precondition(requests.finish(b))
                        precondition(!requests.finish(a))
                    } else {
                        precondition(!requests.finish(a))
                        precondition(requests.pending == second && requests.finish(b))
                    }
                    precondition(requests.pending == nil && !requests.finish(b))
                }
            }
            var requests = FileActionRequests()
            let a = requests.begin(first)
            requests.cancel()
            let b = requests.begin(first)
            precondition(!requests.finish(a) && requests.finish(b))
        }
        print("PASS  Superseded file actions cannot overwrite a newer action in either completion order")
    }

    @MainActor private static func diagnosticFilenames() {
        let filename = "内部 标签-A.ipa"
        let path = URL(fileURLWithPath: "/Users/Demo/" + filename)
        let runner = Runner()
        let batch = runner.beginBatch("正在验证 IPA", files: [path])!
        runner.recordStage("正在准备 " + filename)
        runner.recordBatchFailure("处理 " + filename + " 失败", detail: "读取失败")
        let diagnostic = runner.alertDiagnostic(filename + "：未完成\n+86 188 0000 1111\n读取失败")
        for value in [diagnostic.safeDetail, diagnostic.report] {
            precondition(!value.contains("内部") && !value.contains("188 0000") && value.contains("读取失败"))
        }
        runner.finishBatch(batch)
        let token = String(repeating: "a01122ff", count: 8)
        let other = AlertDiagnostic.independent("写入 未发布 项目.IPA 解密报告失败\n(555) 111-2222\n" + token)
        for value in [other.safeDetail, other.report] {
            precondition(!value.contains("未发布") && !value.contains("111-2222"))
            precondition(value.contains("写入 [文件] 解密报告失败") && value.contains(token))
        }
        var report = TaskDiagnostic(title: "正在验证 某实验室-计划.ipa", tool: "worker")
        report.stage("处理 未公开样本.ipa")
        let sanitized = report.report(detail: "导出 个人文件.ipa 失败", output: "输出 保密结果.ipa 写入失败", secrets: [])
        for original in ["某实验室", "未公开样本", "个人文件", "保密结果"] {
            precondition(!sanitized.contains(original))
        }
        precondition(sanitized.contains("写入失败"))
        print("PASS  Independent and batch diagnostics hide bare IPA names and grouped phone numbers, keeping error context")
    }

    @MainActor private static func diagnosticCombinations(_ root: URL) async throws {
        let token = "代号Alpha"
        let suffixes = [" Release", " Cookie=Demo", " Authorization=Demo", #" {"error":"test.ipa"}"#,
                        #" ["sample.ipa"]"#, " token=Demo", "测试\n换行", "测试\n\n换行", " fallback Cookie=Demo\nTwo.ipa",
                        " Authorization=test\nmore", "\nCookie=sample", "test Set-Cookie: A,B",
                        #" ["Demo.ipa"] 尾巴"#, "A.ipa AppleID=private", #" A\B"#, #" "x".ipa"#]
        for suffix in suffixes {
            let name = token + suffix + ".ipa"
            let json = try JSONSerialization.data(withJSONObject: [
                "error": "open \(name): permission denied", "secret": "DO_NOT_EXPORT", "success": false
            ])
            let row = String(decoding: json, as: UTF8.self)
            let cases = [
                (name + " — 无访问权限", "无访问权限"),
                ("处理 \(name) 失败", ""),
                ("归档解密报告仍未完成：已保存的 IPA“\(name)”已被移走或变化", ""),
                (row, "permission denied"),
                ("A.ipa 和 \(name) -> B.ipa", ""),
                ("A.ipa：已写入，当前位置无法确认（保存后目标文件发生变化，请在 Finder 中检查 \(name)）。", "请在 Finder 中检查")
            ]
            for (text, reason) in cases {
                for names in [[], [name, "A.ipa", "B.ipa", "/Users/Me/" + name, "test.ipa"]] {
                    var task = TaskDiagnostic(title: text, tool: "worker")
                    task.stage(text)
                    let alert = AlertDiagnostic.independent(text, names: names)
                    let report = task.report(detail: text, output: text, secrets: names)
                    let recent = report.components(separatedBy: "最近输出（最多 24,000 字符）\n").last!
                    precondition(alert.detail == text)
                    for safe in [alert.safeDetail, alert.report, report, recent] {
                        precondition(!safe.contains(token) && !safe.contains("DO_NOT_EXPORT"), suffix + safe)
                        precondition(reason.isEmpty || safe.contains(reason), suffix + safe)
                    }
                    if text == row {
                        for record in [alert.safeDetail, recent] {
                            let parsed = try JSONSerialization.jsonObject(with: Data(record.utf8)) as! [String: Any]
                            precondition(parsed["success"] as? Bool == false && parsed["error"] != nil && parsed.count == 2)
                        }
                    }
                }
            }
        }
        print("PASS  \(suffixes.count * 12) registered and fallback diagnostic combinations cover filenames, stages, raw errors and JSON")
        // A blank line is legal in a filename. It can also separate a
        // failure from its explanation or two independent batch entries.
        for suffix in suffixes {
            let name = token + suffix + ".ipa"
            let first = "A.ipa：未完成\n\npermission denied"
            let cases = [
                ["\(name)：未完成\n\npermission denied", "B.ipa：未完成\n\nread failed"],
                [first, "\(name)：未完成\n\nread failed"],
                [first, "恢复保存 \(name) 失败，read failed"],
                [first, "已保存的 IPA“\(name)”已被移走，read failed"],
                [first, "open \(name): read failed"],
                [first, "B.ipa：已写入，当前位置无法确认（保存后目标文件发生变化，请在 Finder 中检查 \(name)）。read failed"]
            ]
            for issues in cases {
                let sections = IPABatchSummary.save.sections(completed: 1, total: 3, cancelled: true, issues: issues)
                let raw = sections.joined(separator: "\n\n")
                for secrets in [[], ["A.ipa", "B.ipa", name]] {
                    let task = TaskDiagnostic(title: "本机检查", tool: "测试")
                    let batch = task.alert(sections: sections, output: "", secrets: secrets)
                    let independent = AlertDiagnostic.independent(raw, names: secrets)
                    for alert in [batch, independent] {
                        precondition(alert.detail == raw && !alert.report.contains(token), suffix + alert.safeDetail)
                        precondition(alert.report.contains("\n错误摘要\n" + alert.safeDetail + "\n\n最近输出"))
                        for part in ["1/3", "批次已取消", "permission denied", "read failed"] {
                            precondition(alert.safeDetail.contains(part), part + alert.safeDetail)
                        }
                    }
                }
            }
        }
        print("PASS  \(suffixes.count * 12) mixed batch cases keep earlier reasons and blank-line filenames private through both alert paths")
        for sep in ["\n", "\n\n", "\r\n", "\n处理 ", "-", " "] {
            let partial = token + sep + "B.ipa"
            for message in ["登记 \(partial) 待保存状态失败", "A.ipa 和 \(partial)", "open \(partial): read failed"] {
                let names = ["A.ipa", "B.ipa"]
                let diagnostic = AlertDiagnostic.independent(message, names: names)
                precondition(!diagnostic.safeDetail.contains(token) && !diagnostic.report.contains(token), message)
            }
        }
        print("PASS  A shorter registered suffix cannot leave the stem of another file in copy or export")
        let headers = ["Cookie: session=PRIVATE.ipa; other=SECRET", "Authorization: Bearer abc.ipa — SECRET",
                       "log Proxy-Authorization: abc.ipa next=SECRET", "Set-Cookie: value=SECRET; Path=/; Test=A.ipa"]
        for text in headers {
            let copy = TaskDiagnostic.safeDetail(text, secrets: ["A.ipa"])
            let report = TaskDiagnostic(title: "test", tool: "worker").report(detail: text, output: text, secrets: ["A.ipa"])
            for value in [copy, report] { precondition(!value.contains("SECRET") && !value.contains("PRIVATE"), value) }
        }
        print("PASS  Real headers keep credentials private even with file suffixes and punctuation")
        let mixed = #"worker {"success":false,"error":"open A.ipa: permission denied","private":"SECRET"} open B.ipa: read failed"#
        for names in [[], ["A.ipa", "B.ipa"]] {
            let copy = TaskDiagnostic.safeDetail(mixed, secrets: names)
            let report = TaskDiagnostic(title: "test", tool: "worker").report(detail: mixed, output: mixed, secrets: names)
            let recent = report.components(separatedBy: "最近输出（最多 24,000 字符）\n").last!
            for value in [copy, recent] {
                precondition(value.contains("permission denied") && value.contains("read failed") && !value.contains("SECRET"))
            }
        }
        print("PASS  A JSON error followed by another file action retains both reasons and drops unlisted fields")
        let runner = Runner()
        let input = root.appendingPathComponent(token + " Cookie=Demo.ipa")
        let chosen = root.appendingPathComponent(token + #" ["preview.ipa"].ipa"#)
        let published = root.appendingPathComponent(token + #" {"error":"nested.ipa"}.ipa"#)
        let id = runner.beginBatch("文件操作", files: [input])!
        _ = await runner.savePublication(to: chosen) { throw DeskError("no space") }
        runner.recordBatchFailure("登记 \(chosen.lastPathComponent) 待保存状态失败", detail: "no space")
        _ = try await runner.savePublication(to: chosen) { Core.Publication(url: published, stamp: nil, parent: nil) }.get()
        runner.recordBatchFailure("复核 \(published.lastPathComponent) 输出失败", detail: "read failed")
        runner.finishBatch(id)
        let issues = ["\(input.lastPathComponent)：未保存（no space）。",
            "\(chosen.lastPathComponent)：已写入，当前位置无法确认（保存后目标文件发生变化，请在 Finder 中检查 \(published.lastPathComponent)）。"]
        let sections = IPABatchSummary.save.sections(completed: 1, total: 2, cancelled: true, issues: issues)
        let raw = sections.joined(separator: "\n\n")
        let failure = runner.alertDiagnostic(sections: sections)
        for value in [failure.safeDetail, failure.report] {
            for key in [token, "Cookie=", "nested.ipa", "preview.ipa"] { precondition(!value.contains(key), value) }
            for kept in ["1/2", "批次已取消", "no space", "请在 Finder 中检查"] { precondition(value.contains(kept), value) }
        }
        let destination = root.appendingPathComponent("summary-" + UUID().uuidString + ".txt")
        defer { try? FileManager.default.removeItem(at: destination) }
        try Core.exportDiagnosticData(Data(failure.report.utf8), to: Core.OutputTarget(destination))
        let exported = try String(contentsOf: destination, encoding: .utf8)
        precondition(exported == failure.report && failure.detail == raw)
        print("PASS  Real diagnostic export keeps saved and retried names private and matches the alert snapshot")
    }

    @MainActor private static func verifyDiagnosticBoundaries(root: URL) async throws {
        let token = "内部项目Alpha"
        for sep in ["\n", "\r", "\r\n", "\n发行\n"] {
            let name = token + sep + "构建样本.IPA"
            for text in [name + "：写入失败", "已保存的 IPA“\(name)”已被移走", "登记 \(name) 待保存状态失败"] {
                let d = AlertDiagnostic.independent(text)
                precondition(d.detail == text)
                for shareable in [d.safeDetail, d.report] {
                    precondition(!shareable.contains(token) && !shareable.contains("构建样本"))
                }
            }
        }
        print("PASS  Independent alerts protect bare and quoted multiline IPA names without changing the original")

        let examples = [
            ("登记 样本.ipa 待保存状态失败", "登记 [文件] 待保存状态失败"),
            ("放弃保存 样本.ipa", "放弃保存 [文件]"),
            ("登记 内部（甲）\n样本 (2).ipa 失败", "登记 [文件] 失败"),
            ("读取 测试版 [1234].IPA 失败", "读取 [文件] 失败"),
            ("恢复保存 样本.ipa 失败", "恢复保存 [文件] 失败"),
            ("后续失败：处理 样本.ipa 失败", "后续失败：处理 [文件] 失败"),
            ("已写入，当前位置无法确认（保存后目标文件发生变化，请在 Finder 中检查 样本.ipa）。",
             "已写入，当前位置无法确认（保存后目标文件发生变化，请在 Finder 中检查 [文件]）。"),
            ("已保存的 IPA“客户（测试）\n样本.ipa”已被移走", "已保存的 IPA“[文件]”已被移走"),
            ("从 甲 1.ipa 重命名为 乙 2.ipa 后失败", "从 [文件] 重命名为 [文件] 后失败")
        ]
        for (text, expected) in examples {
            var task = TaskDiagnostic(title: "本地操作", tool: "worker")
            task.stage(text)
            let report = task.report(detail: "测试", output: "", secrets: [])
            precondition(TaskDiagnostic.safeDetail(text) == expected, "missing error context: \(text)")
            precondition(report.contains(expected), "missing stage: \(text)")
        }
        print("PASS  Filename fallback preserves each stage, Finder guidance and the separator between filenames")

        for filename in ["样本 1.ipa", "未发布\n样本.ipa"] {
            let json = try JSONSerialization.data(withJSONObject: ["error": "open \(filename): permission denied", "success": false])
            let text = String(decoding: json, as: UTF8.self)
            let task = TaskDiagnostic(title: "测试", tool: "worker")
            let report = task.report(detail: text, output: text, secrets: [])
            let records = report.components(separatedBy: "\n").filter { $0.hasPrefix("{") }
            precondition(records.count == 2)
            for line in [TaskDiagnostic.safeDetail(text)] + records {
                let obj = try JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
                precondition(obj["error"] as? String == "open [文件]: permission denied" && obj["success"] as? Bool == false)
            }
        }
        let unusual = token + "\n{\"message\":\"other.ipa\"}\n内测.ipa"
        let tracked = AlertDiagnostic.independent("登记 \(unusual) 失败", names: [unusual])
        for text in [tracked.safeDetail, tracked.report] {
            precondition(!text.contains(token) && !text.contains("内测") && text.contains("登记 [文件] 失败"))
        }
        print("PASS  Redacted JSON detail and recent output remain parseable with keys and failure reason intact")

        let file = root.appendingPathComponent(token + "(A)\n样本.ipa")
        try Data("private sample".utf8).write(to: file)
        let stamp = IPAFileFact.readable(file).stamp!
        let runner = Runner()
        let result = try await runner.trashFiles([file], expected: [file.path: stamp], move: { _ in
            throw DeskError("mock move refused")
        }).get()
        precondition(result.removed.isEmpty && result.failures.count == 1 && IPAFileFact.read(file).stamp == stamp)
        let alert = runner.alertDiagnostic(Core.trashFailureMessage(moved: 0, failures: result.failures))
        for text in [alert.safeDetail, alert.report] {
            precondition(!text.contains(token) && text.contains("mock move refused"))
        }
        print("PASS  Trash failures mask the exact input name in both copy and export without moving the sample")

        let batch = runner.beginBatch("保存测试", files: [file])!
        let chosen = root.appendingPathComponent("另存客户（甲）\n自定文件.ipa")
        let final = root.appendingPathComponent("改名客户（乙）\n自定文件 2.ipa")
        _ = await runner.savePublication(to: chosen) { throw DeskError("write failed") }
        runner.recordBatchFailure("登记 \(file.lastPathComponent) 待保存状态失败", detail: chosen.lastPathComponent)
        _ = try await runner.savePublication(to: chosen) { Core.Publication(url: final, stamp: nil, parent: nil) }.get()
        runner.recordBatchFailure("恢复保存 \(file.lastPathComponent) 失败", detail: final.lastPathComponent)
        runner.finishBatch(batch)
        let detail = runner.alertDiagnostic("\(chosen.lastPathComponent) 与 \(final.lastPathComponent) 写入失败")
        for text in [detail.safeDetail, detail.report] {
            precondition(!text.contains(token) && !text.contains("另存客户") && !text.contains("改名客户"))
            precondition(text.contains("写入失败"))
        }
        precondition(detail.report.contains("登记") && detail.report.contains("恢复保存"))
        print("PASS  Failed save, retry and final publication keep all input and output names private")
    }

    private static func verifyFilenameFragments() throws {
        let privateText = "项目秘密Alpha"
        let suffixes = ["", "\n预览", "，乙组", "：预览", " 甲, Test", "-A 与 B", " and Beta",
                        "\n\n预览", "”未签", " 2026 (2)", "【内部】", "=甲", "|甲", "➤(甲) 1",
                        "(甲 (乙))", "[Beta]", "\t样本", "-O'Neil", " 汉字 #1", "🧪", " \n处理 预览",
                        "“试用”Beta", " 'v1' \"Release\"", "；标题", "，处理 二", "\r\n\r\n处理 二"]
        for suffix in suffixes {
            let name = privateText + suffix + ".IPA"
            let text = "登记 \(name) 待保存状态失败"
            for names in [[], [name]] {
                let d = AlertDiagnostic.independent(text, names: names)
                precondition(d.detail == text)
                for safe in [d.safeDetail, d.report] {
                    precondition(!safe.contains(privateText) && safe.contains("登记 ") && safe.contains(" 待保存状态失败"))
                }
            }
            let json = try JSONSerialization.data(withJSONObject: ["error": "open \(name): permission denied", "success": false])
            let record = String(decoding: json, as: UTF8.self)
            var task = TaskDiagnostic(title: "保存", tool: "worker")
            task.stage(text)
            let report = task.report(detail: record, output: "worker " + record, secrets: [])
            precondition(!report.contains(privateText) && report.contains("登记 [文件] 待保存状态失败"))
            let rows = report.split(separator: "\n").filter { $0.hasPrefix("{") }
            precondition(rows.count == 2)
            for row in rows {
                let object = try JSONSerialization.jsonObject(with: Data(row.utf8)) as! [String: Any]
                precondition(object["success"] as? Bool == false && object["error"] as? String == "open [文件]: permission denied")
            }
        }
        print("PASS  Quoted, punctuated and multiline basenames stay private in alerts, stages and prefixed JSON")
        for (text, expected) in [
            ("加载失败\nA.ipa：权限不足", "加载失败\n[文件]：权限不足"),
            ("系统错误\n加载失败\nA.ipa：权限不足", "系统错误\n加载失败\n[文件]：权限不足"),
            ("用户提示：读取失败\nA.ipa：原因", "用户提示：读取失败\n[文件]：原因"),
            ("操作失败\n正在写入 A.ipa：磁盘满", "操作失败\n正在写入 [文件]：磁盘满"),
            ("写入 旧版 A.ipa 失败，尝试恢复 新版 B.ipa 未成功", "写入 [文件] 失败，尝试恢复 [文件] 未成功"),
            ("处理 A.ipa 失败\n后续失败：处理 B.ipa 失败", "处理 [文件] 失败\n后续失败：处理 [文件] 失败"),
            ("A.ipa 和 B.ipa -> C.ipa", "[文件] 和 [文件] -> [文件]"),
            ("归档解密报告仍未完成：已保存的 IPA“内部项目Alpha“试用”Beta.ipa”已被移走",
             "归档解密报告仍未完成：已保存的 IPA“[文件]”已被移走")
        ] {
            let diagnostic = AlertDiagnostic.independent(text)
            precondition(diagnostic.safeDetail == expected && diagnostic.report.contains(expected), text)
        }
        print("PASS  Separate failure lines, nested archive quotes and multi-file reasons survive redaction")
    }

    // Imported from the build 90 audit. Keep the raw local error, the shared
    // summary, and the recent-output section under independent assertions.
    private static func verifyDiagnosticRecords() throws {
        let token = "内部代号Alpha"
        let common = "Demo.ipa"
        let otp = "ACCOUNT-TEST"
        var task = TaskDiagnostic(title:"测试",tool:"文件操作")
        task.stage("加载失败")
        task.finish("失败")
        let samples: [(String,String,[String])] = [
          ("two errors","open A.ipa: permission denied\nopen B.ipa: read failed",[]),
          ("different rows","处理 A.ipa 失败：空间不足\n处理 B.ipa 失败：无权限",[]),
          ("unknown stage","核对原件失败，无法读取 \(token).ipa，请检查文件",[]),
          ("known stage","后续失败：处理 \(token).ipa 失败",[]),
          ("line reason","操作失败\n磁盘空间不足\n\(token).ipa：无法写入",[]),
          ("tracked mixed suffix","正在读取 \(token)-Demo.ipa 出错",[common]),
          ("both tracked","正在读取 \(token)-Demo.ipa 出错",[common,token+"-Demo.ipa"]),
          ("bracket prefix","[worker] {\"error\":\"open \(token).ipa: permission denied\",\"success\":false}",[]),
          ("worker prefix","worker {\"error\":\"open \(token).ipa: permission denied\",\"success\":false}",[]),
          ("jsonline","登记 \(token)\n{\"error\":\"middle.ipa\"}\n尾巴.ipa 失败",[]),
          ("jsonline-exact","登记 \(token)\n{\"error\":\"middle.ipa\"}\n尾巴.ipa 失败",[token+"\n{\"error\":\"middle.ipa\"}\n尾巴.ipa"]),
          ("inline-key","登记 \(token)\ntoken=preview.ipa 待保存状态失败",[]),
          ("address","登记 \(token) jane@example.ipa 待保存状态失败",[]),
          ("uri","登记 \(token) https:local.ipa 待保存状态失败",[]),
          ("dot secret","写入 \(token).ipa 失败",[".ipa"]),
          ("nested","登记 \(token)“测试” Beta.ipa 失败",[]),
          ("lossy known","登记 \(token)“测试” Beta.ipa 失败",["Beta.ipa"]),
          ("plain reason","\(token).ipa：该 IPA 可能已被替换。\n\(token)2.ipa：报告写入失败。",[]),
          ("redact after line","读取 \(token) 甲.ipa: denied\n\(token) 乙.ipa: ok",[]),
          ("path in detail","open /Users/demo/\(token).ipa: permission denied\nopen /Users/demo/b.ipa: read failed",[]),
          ("path private","操作 \(token)@demo.ipa 错误",[token+"@demo.ipa"]),
          ("space prefix","登记 \(token)@demo.ipa 待保存状态失败",[]),
          ("line with json","{\"error\":\"open \(token).ipa: permission denied\",\"success\":false}\n\(token).ipa：写入失败",[]),
          ("credentials","open \(token).ipa: permission denied\npassword=\(otp)",[]),
          ("bracket item","登记 \(token)\n[\"middle.ipa\"]\nTail.ipa",[]),
          ("exact with bracket","登记 \(token)\n[\"middle.ipa\"]\nTail.ipa",[token+"\n[\"middle.ipa\"]\nTail.ipa"]),
          ("escaped","{\"error\":\"open \(token)\\u002eipa: permission denied\",\"success\":false}",[]),
          ("two json","{\"error\":\"open \(token).ipa: permission denied\",\"success\":false} {\"error\":\"open \(token).ipa: read failed\",\"success\":false}",[])
        ]
        for (tag, message, names) in samples {
            let alert = AlertDiagnostic.independent(message, names: names)
            let report = task.report(detail: "摘要", output: message, secrets: names)
            let output = report.components(separatedBy: "最近输出（最多 24,000 字符）\n").last!
            precondition(alert.detail == message && alert.report.contains(alert.safeDetail), tag)
            for text in [alert.safeDetail, alert.report, output] {
                precondition(!text.contains(token) && !text.contains(otp) && !text.contains("尾巴"), tag)
                if tag == "different rows" {
                    precondition(text.contains("处理 [文件] 失败：空间不足\n处理 [文件] 失败：无权限"), tag)
                } else if tag == "two errors" {
                    precondition(text.contains("open [文件]: permission denied\nopen [文件]: read failed"), tag)
                } else if tag == "plain reason" {
                    precondition(text.contains("该 IPA 可能已被替换。") && text.contains("报告写入失败。"), tag)
                } else if tag == "path in detail" {
                    precondition(text.contains("permission denied\nopen [本地路径]: read failed"), tag)
                } else if tag == "line reason" {
                    precondition(text.contains("操作失败\n磁盘空间不足\n[文件]"), tag)
                } else if tag == "unknown stage" {
                    precondition(text.contains("核对原件失败，无法读取 [文件]，请检查文件"), tag)
                }
            }
            if ["bracket prefix", "worker prefix", "escaped", "two json"].contains(tag) {
                for value in [alert.safeDetail, output] {
                    let records = value.replacingOccurrences(of: "} {", with: "}\n{").split(separator: "\n")
                    precondition(records.count == (tag == "two json" ? 2 : 1))
                    for (i, row) in records.enumerated() {
                        let start = row.firstIndex(of: "{")!
                        let json = try JSONSerialization.jsonObject(with: Data(row[start...].utf8)) as! [String: Any]
                        let reason = i == 0 ? "permission denied" : "read failed"
                        precondition(json["error"] as? String == "open [文件]: " + reason && json["success"] as? Bool == false, tag)
                    }
                }
            }
        }
        print("PASS  All 28 diagnostic fixtures mask filename fragments and preserve reasons and JSON in copy and export")
        for sep in ["\n", "\r", "\r\n"] {
            let raw = "open A.ipa: permission denied" + sep + "open B.ipa: read failed"
            let safe = TaskDiagnostic.safeDetail(raw, secrets: ["B.ipa", "A.ipa"])
            precondition(safe == "open [文件]: permission denied\nopen [文件]: read failed")
        }
        let tricky = token + #" \u0061@x.ipa"#
        let row = try JSONSerialization.data(withJSONObject: ["error": "open \(tricky): read failed",
                                                              "success": false, "private": otp])
        let json = String(decoding: row, as: UTF8.self)
        let combined = "[worker] \(json) \(json)"
        task.stage("登记 \(tricky) 待保存状态失败")
        let value = task.report(detail: combined, output: combined, secrets: [tricky, "x.ipa"])
        precondition(!value.contains(token) && !value.contains(otp))
        precondition(value.components(separatedBy: "read failed").count == 5 && value.contains("待保存状态失败"))
        print("PASS  LF, CR, CRLF, escaped literal filenames, known suffixes and multiple JSON records preserve failure context")
        // Keep the scale samples deterministic. Machine-specific timings
        // aren't a correctness condition for the regular or TSan builds.
        for count in [32, 128, 256] {
            let names = (0..<count).map { "测试文件编号_\($0).ipa" }
            var batch = TaskDiagnostic(title: "测试", tool: "文件操作")
            for name in names { batch.stage("正在处理 " + name) }
            let message = batch.report(detail: "多个错误", output: "处理结束",
                secrets: names + names.map { "/Users/mock/" + $0 })
            precondition(!message.contains("测试文件编号") && !message.contains("/Users/mock"))
            precondition(message.components(separatedBy: "正在处理 [文件]").count == min(count, 128) + 1)
            precondition(message.contains("多个错误") && message.contains("处理结束"))
        }
        print("PASS  Batch diagnostic fixtures with 32, 128 and 256 names keep the most recent 128 masked stages")
    }

    @MainActor private static func verifyAccountAndVersionChoices() {
        let first = UUID(), second = UUID()
        let request = SetupIPARequest(account: first)
        precondition(request.isCurrent(request, selected: first))
        precondition(!request.isCurrent(request, selected: second))
        precondition(!request.isCurrent(nil, selected: first))
        precondition(!request.isCurrent(SetupIPARequest(account: first), selected: first))
        print("PASS  Pending file verification belongs to one account and only the most recent choice")

        let catalog = DownloadCatalog()
        catalog.changeAccount(first)
        catalog.selectApp("42")
        catalog.versions = [CatalogHistoryVersion(id: "123", version: "1.0", date: "")]
        catalog.versionsLoaded = true
        catalog.details["123"] = CatalogVersion(externalVersionID: "123", displayVersion: "1.0", releaseDate: nil)
        catalog.metadataError = "old"
        catalog.recordPurchaseStatus(.owned, for: "42", accountID: first)
        precondition(catalog.applyVersion("123"))
        catalog.changeAccount(second)
        precondition(catalog.selectedVersion == "123" && catalog.versionsLoaded && catalog.versions.count == 1)
        precondition(catalog.details.isEmpty && catalog.metadataError == nil && catalog.purchaseStatus.isEmpty)
        precondition(catalog.applyVersion("000987"))
        catalog.changeAccount(first)
        catalog.selectCountry("JP")
        precondition(catalog.selectedVersion == "987" && catalog.versionArguments.last == "987")
        precondition(catalog.purchaseStatus["42"] == .owned)
        catalog.selectApp("43")
        precondition(catalog.selectedVersion.isEmpty)
        catalog.selectedVersion = "invalid"
        catalog.changeAccount(second)
        precondition(catalog.selectedVersion.isEmpty)
        print("PASS  Version selection follows the app while account data is isolated, including manual IDs and region changes")
    }

    private static func saveRecovery(_ root: URL) throws {
        let fm = FileManager.default
        let directory = root.appendingPathComponent("save")
        let offline = root.appendingPathComponent("offline")
        try Core.privateDirectory(directory)
        let original = directory.appendingPathComponent("existing.ipa")
        let result = directory.appendingPathComponent("temporary.ipa")
        let alternative = directory.appendingPathComponent("alternative.ipa")
        try Data("old".utf8).write(to: original)
        try Data("new".utf8).write(to: result)
        let target = try Core.OutputTarget(original)
        try fm.moveItem(at: directory, to: offline)
        do { try target.commit(result); preconditionFailure("saved to unavailable folder") } catch {}
        var decisions = 0, invalid = 0
        let next = target.recover(protecting: original, decide: {
            decisions += 1
            switch decisions {
            case 1:
                try! fm.moveItem(at: offline, to: directory)
                return .choose(nil)
            case 2: return .choose(original.appendingPathComponent("invalid.ipa"))
            case 3: return .choose(original)
            case 4: return .choose(alternative)
            default: preconditionFailure("unexpected prompt")
            }
        }, invalid: { _ in invalid += 1 })
        precondition(next?.url == alternative && decisions == 4 && invalid == 2)
        precondition(try! Data(contentsOf: result) == Data("new".utf8))
        precondition(target.recover(decide: { .abandon }, invalid: { _ in preconditionFailure() }) == nil)
        let retry = target.recover(decide: { .retry }, invalid: { _ in preconditionFailure() })
        precondition(retry?.url == original && retry?.original == target.original)
        try next!.commit(result)
        precondition(try! Data(contentsOf: original) == Data("old".utf8))
        precondition(try! Data(contentsOf: alternative) == Data("new".utf8))
        print("PASS  01 Cancel and invalid targets preserve the original destination and the staged result")
    }

    private static func jobIsolation(_ root: URL) throws {
        let fm = FileManager.default
        let a = UUID(), b = UUID()
        let directory = root.appendingPathComponent("jobs-folder")
        let moved = root.appendingPathComponent("jobs-away")
        try Core.privateDirectory(directory)
        let stage = try WorkStage.create(beside: directory.appendingPathComponent("file.ipa"), root: root, accountID: a)
        var record = try JSONSerialization.jsonObject(with: Data(contentsOf: stage.registry)) as! [String: Any]
        record["pid"] = Int32.max
        try Core.writeJSON(record, to: stage.registry)
        let broken = stage.registry.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".json")
        let damaged = Data("{".utf8)
        try damaged.write(to: broken)
        let listing = try WorkStage.review(for: a, root: root, beforeDeletion: true)
        precondition(listing.records.map(\.id) == [stage.id])
        precondition(listing.damaged.map(\.standardizedFileURL) == [broken.standardizedFileURL])
        precondition(listing.warning?.contains(broken.lastPathComponent) == true)
        try fm.moveItem(at: directory, to: moved)
        do {
            _ = try WorkStage.review(for: a, root: root, beforeDeletion: true)
            preconditionFailure("offline account should fail preflight")
        } catch is DeskError {}
        let other = try WorkStage.review(for: b, root: root, beforeDeletion: true)
        precondition(other.records.isEmpty && other.warning != nil)
        try WorkStage.removeAccountJobs(b, root: root)
        precondition(fm.fileExists(atPath: stage.registry.path))
        try fm.moveItem(at: moved, to: directory)
        try WorkStage.removeAccountJobs(a, root: root)
        precondition(!fm.fileExists(atPath: stage.registry.path))
        let active = try WorkStage.create(beside: directory.appendingPathComponent("next.ipa"), root: root, accountID: a)
        do {
            _ = try WorkStage.review(for: a, root: root, beforeDeletion: true)
            preconditionFailure("active job must block deletion")
        } catch is DeskError {}
        record["id"] = active.id.uuidString
        record["path"] = active.directory.path
        try Core.writeJSON(record, to: active.registry)
        do {
            try WorkStage.recover(root: root)
            preconditionFailure("damaged registration must be reported")
        } catch let error as DeskError { precondition(error.localizedDescription.contains(broken.lastPathComponent)) }
        precondition(!fm.fileExists(atPath: active.directory.path) && !fm.fileExists(atPath: active.registry.path))
        precondition(try! Data(contentsOf: broken) == damaged)
        print("PASS  02 Damaged job retained, valid jobs listed, unrelated account unblocked and offline job detected before deletion")
    }

    @MainActor private static func changes(for rows: [DownloadedIPA], using observer: IPAReferenceMonitor? = nil) async -> DownloadHistory.Maintenance {
        let monitor = observer ?? IPAReferenceMonitor()
        return await withCheckedContinuation { continuation in
            monitor.refresh(Set(rows.map { $0.url.standardizedFileURL }), downloads: rows) { _, changes in
                continuation.resume(returning: changes)
            }
        }
    }

    @MainActor private static func historyIntegrity(_ root: URL) async throws {
        let fm = FileManager.default
        let suite = "local.unfairplay.history-audit." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let inbox = root.appendingPathComponent("inbox")
        let moved = root.appendingPathComponent("renamed")
        try Core.privateDirectory(inbox)
        func fixture(_ name: String) throws -> DownloadedIPA {
            let url = inbox.appendingPathComponent(name + ".ipa")
            try Data(name.utf8).write(to: url)
            return DownloadedIPA(url: url, appName: name, stamp: try Core.fileStamp(url))
        }
        let old = try fixture("old"), new = try fixture("new")
        let dataRoot = root.appendingPathComponent("locked")
        let writer = Store(root: dataRoot, downloadDefaults: defaults)
        precondition(writer.updateDownloads { $0 = [old] })
        let reader = Store(root: dataRoot, downloadDefaults: defaults)
        precondition(writer.canEditDownloads && !reader.storageReady && !reader.canEditDownloads)
        precondition(writer.updateDownloads { $0.insert(new, at: 0) })
        try fm.removeItem(at: old.url)
        let stale = await changes(for: reader.downloadHistory.entries)
        precondition(stale.removed == [old.identity])
        precondition(!reader.updateDownloads(stale.apply))
        precondition(!reader.updateDownloads { $0.removeAll() })
        precondition(DownloadHistory(defaults: defaults).entries == [new, old])
        precondition(writer.updateDownloads(stale.apply))
        precondition(DownloadHistory(defaults: defaults).entries == [new])
        let replacement = try fixture("old")
        precondition(writer.updateDownloads { $0.append(replacement) })
        writer.removeTrashedDownloads([old.id], expected: [old.id: old.stamp!])
        reader.removeTrashedDownloads([replacement.id], expected: [replacement.id: replacement.stamp!])
        precondition(DownloadHistory(defaults: defaults).entries == [new, replacement])
        writer.removeTrashedDownloads([replacement.id], expected: [replacement.id: replacement.stamp!])
        precondition(DownloadHistory(defaults: defaults).entries == [new])
        print("PASS  03 Second store cannot overwrite history and stale cleanup keeps newer entries")

        let key = DownloadHistory.key
        let valid = try JSONSerialization.jsonObject(with: JSONEncoder().encode(new))
        let mixed = try JSONSerialization.data(withJSONObject: [valid, ["url": "file:///missing-name.ipa"], NSNull()])
        defaults.set(mixed, forKey: key)
        let recovered = DownloadHistory(defaults: defaults)
        precondition(recovered.skipped == 2 && recovered.entries == [new])
        let additional = try fixture("additional")
        precondition(writer.updateDownloads { $0.insert(additional, at: 0) })
        precondition(DownloadHistory(defaults: defaults).entries == [additional, new])
        func backedUp(_ bytes: Data) -> Bool {
            defaults.dictionaryRepresentation().contains { name, value in
                name.hasPrefix(key + ".backup.") && value as? Data == bytes
            }
        }
        precondition(backedUp(mixed) && writer.downloadRecoveryNotice?.contains("2 条") == true)
        let allInvalid = Data("[null,{}]".utf8)
        defaults.set(allInvalid, forKey: key)
        precondition(!writer.updateDownloads { $0.append(new) })
        precondition(writer.downloadHistory.unreadable && defaults.data(forKey: key) == allInvalid)
        let truncated = Data("[{".utf8)
        defaults.set(truncated, forKey: key)
        precondition(!writer.updateDownloads { $0.append(additional) })
        precondition(writer.downloadHistory.unreadable && defaults.data(forKey: key) == truncated)
        precondition(!reader.updateDownloads(rebuild: true) { _ in })
        precondition(writer.updateDownloads(rebuild: true) { _ in })
        precondition(backedUp(truncated) && writer.canEditDownloads && writer.downloadHistory.entries.isEmpty)
        precondition(writer.downloadRecoveryNotice?.contains("重建") == true)
        precondition(!writer.updateDownloads(rebuild: true) { _ in preconditionFailure("valid list reset") })
        print("PASS  04 Mixed rows salvaged and backed up, truncated history preserved until explicit rebuild")

        var legacy = valid as! [String: Any]
        legacy.removeValue(forKey: "parent")
        defaults.set(try JSONSerialization.data(withJSONObject: [legacy]), forKey: key)
        let previous = DownloadHistory(defaults: defaults).entries
        precondition(previous.count == 1 && previous[0].parent == nil)
        let verified = await changes(for: previous)
        precondition(verified.parents.count == 1 && writer.updateDownloads(verified.apply))
        precondition(DownloadHistory(defaults: defaults).entries == [new])
        try fm.moveItem(at: inbox, to: moved)
        try Core.privateDirectory(inbox)
        let monitor = IPAReferenceMonitor()
        let replaced = await changes(for: [new], using: monitor)
        let unverified = await changes(for: previous)
        precondition(replaced.isEmpty && unverified.isEmpty)
        precondition(monitor.facts[new.url.standardizedFileURL] == .unverifiedFolder)
        try fm.removeItem(at: inbox)
        try fm.moveItem(at: moved, to: inbox)
        try fm.removeItem(at: new.url)
        let gone = await changes(for: [new])
        precondition(gone.removed == [new.identity])
        print("PASS  08 Legacy directory migrated only on verified match, same-volume replacement directory rejected")
    }

    private static func catalogFallback() async throws {
        let empty = Data(#"{"results":[]}"#.utf8)
        let found = Data(#"{"results":[{"trackId":42,"bundleId":"org.demo.reader","trackName":"Example.com"}]}"#.utf8)
        for (term, expected) in [("Example.com", ["bundleId", "term"]), ("1.1.1.1", ["bundleId", "term"]),
                                 ("Example", ["term"]), ("org.demo.reader", ["bundleId"]),
                                 ("42", ["id"]), ("https://apps.apple.com/us/app/id42", ["id"])] {
            var requests: [String] = []
            let rows = try await CatalogService.search(term, country: "JP") { url, _ in
                let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
                precondition(items.contains(URLQueryItem(name: "country", value: "JP")))
                let item = items[0]
                requests.append(item.name)
                if item.name == "term" { precondition(item.value == term && url.path == "/search") }
                return item.name == "bundleId" && term != "org.demo.reader" ? empty : found
            }
            precondition(requests == expected && rows.map(\.id) == [42])
        }
        var attempts = 0
        do {
            _ = try await CatalogService.search("Example.com", country: "US") { _, _ in
                attempts += 1
                throw URLError(.timedOut)
            }
            preconditionFailure("lookup error swallowed")
        } catch is URLError { precondition(attempts == 1) }
        print("PASS  06 Dotted names fall back only after an empty exact lookup, IDs and links remain exact")
    }

    @MainActor private static func lookupRetry() async throws {
        let app = try JSONDecoder().decode(CatalogApp.self, from: Data(
            #"{"trackId":42,"bundleId":"org.demo.reader","trackName":"Example.com","price":3,"formattedPrice":"3 USD"}"#.utf8))
        let catalog = DownloadCatalog()
        catalog.selectApp("42")
        await catalog.lookUpAppName("42") { _, _ in throw URLError(.timedOut) }
        precondition(catalog.appLookupFailed && catalog.isWaitingForAppName("42"))
        catalog.selectApp(nil)
        catalog.selectApp("42")
        await catalog.lookUpAppName("42") { _, _ in [app] }
        precondition(!catalog.appLookupFailed && catalog.app(for: "42")?.name == "Example.com")
        precondition(catalog.app(for: "42")?.priceText == "3 USD")
        catalog.selectApp("43")
        await catalog.lookUpAppName("43") { _, _ in throw URLError(.networkConnectionLost) }
        precondition(catalog.appLookupFailed && catalog.isWaitingForAppName("43"))
        await catalog.lookUpAppName("43") { _, _ in [] }
        precondition(!catalog.appLookupFailed && !catalog.isWaitingForAppName("43"))
        await catalog.lookUpAppName("43") { _, _ in preconditionFailure("repeated successful empty lookup") }
        print("PASS  07 Failed lookup retried on reopen, valid empty response remains cached")
    }

    private static func verifyLibraryPresentation(_ files: [URL], _ entries: [URL: IPAStatusEntry],
                                                  _ facts: [URL: IPAFileFact]) {
        func list(_ filter: IPAListFilter = .all, query: String = "", grouped: Bool = false,
                  collapsed: Set<IPAListCategory> = [], observed: [URL: IPAFileFact]? = nil) -> IPAListResults {
            IPAListResults(files: files, statuses: entries, observed: observed ?? facts, query: query,
                           filter: filter, grouped: grouped, collapsed: collapsed)
        }
        var pending = IPAImportQueue()
        let first = pending.begin(), second = pending.begin()
        let pair = IPAImportQueue.Batch.inspect([files[0], files[1]], requested: 2)
        precondition(pending.finish(second, pair).isEmpty)
        pending.deselect([files[0]])
        let third = pending.begin()
        let ready = pending.finish(first, pair)
        precondition(ready.flatMap(\.items).map { $0.0 } == [files[1], files[1]])
        precondition(ready.map(\.deselected) == [1, 1])
        precondition(pending.finish(third, pair).flatMap(\.items).map { $0.0 } == Array(files.prefix(2)))
        precondition(!pending.pending)
        print("PASS  Deselecting one row preserves unrelated pending imports and respects later explicit additions")

        let all = list()
        precondition(all.rows.map(\.id) == files && all.groups.isEmpty)
        precondition(all.counts == [.all: 8, .encrypted: 3, .permasigned: 2, .clear: 1, .unknown: 2])
        precondition(list(.unknown).rows.map(\.id) == [files[5], files[7]])
        let filtered = IPAListFilter.allCases.filter { $0 != .all }.flatMap { list($0).rows.map(\.id) }
        precondition(filtered.count == files.count && Set(filtered) == Set(files))
        precondition(list(.permasigned).rows.map(\.id) == Array(files.prefix(2)))
        precondition(list(.clear).rows.map(\.id) == [files[4]])
        precondition(list(.encrypted, query: "  READER ").rows.map(\.id) == [files[2]])
        precondition(list(query: " READER ").counts == [.all: 3, .encrypted: 1, .permasigned: 2])
        precondition(list(.encrypted, query: ".a775.").rows.map(\.id) == [files[3]])
        precondition(list(query: "sample.ID5").rows.map(\.id) == [files[5]])
        precondition(list(query: "no-such-ipa").rows.isEmpty)
        print("PASS  Verification library keeps sort order, counts searched metadata and distinguishes original, signed, clear and unknown rows")

        var selection = IPASelection()
        selection.add(files[0], stamp: facts[files[0]]!.stamp!)
        let encrypted = list(.encrypted)
        encrypted.toggleAll(in: &selection)
        precondition(selection.files == [files[0], files[2], files[3], files[6]])
        precondition(encrypted.allSelected(in: selection))
        precondition(encrypted.hidden(in: selection) == [files[0]])
        precondition(list(query: "no-such-ipa").hidden(in: selection) == selection.files)
        precondition(all.hidden(in: selection).isEmpty)
        encrypted.toggleAll(in: &selection)
        precondition(selection.files == [files[0]])
        let groups = list(grouped: true, collapsed: [.encrypted, .unknown])
        precondition(groups.groups[.encrypted]?.count == 3 && groups.groups[.unknown]?.count == 2)
        precondition(groups.visible == [files[0], files[1], files[4]])
        groups.toggleAll(in: &selection)
        precondition(selection.files == [files[0], files[1], files[4]])
        precondition(list(collapsed: [.encrypted]).visible == Set(files))
        print("PASS  Select-all and deselect-all affect only visible verification rows and preserve choices in other filters")

        var replaced = facts
        replaced[files[1]] = facts[files[2]]
        replaced[files[3]] = .denied
        let changed = list(observed: replaced)
        precondition(changed.rows[1].category == .unknown && changed.rows[1].file.entry == nil)
        precondition(changed.rows[3].file.stamp == nil && !changed.selectable.contains { $0.id == files[3] })
        precondition(list(query:"sample.id1", observed:replaced).rows.isEmpty)
        let old = selection.stamps[files[1]]
        changed.toggleAll(in: &selection)
        precondition(selection.stamps[files[1]] == old && selection.stamps[files[3]] == nil)
        print("PASS  Verification library discards stale names and metadata without silently repinning a selected replacement")

        let profile = Profile(id: UUID(), name: "Test")
        let metadata = entries[files[2]]!.metadata
        func hint(_ selectors: Set<String>, selected: UUID?) -> IPAModelHint? {
            IPAModelHint.resolve(metadata, profiles: [profile], selected: selected, selectors: [profile.id: selectors],
                                 states: [profile.id: .valid])
        }
        let required = Set(metadata.selectorIDs!)
        precondition(hint(required, selected: profile.id)?.match == .matched)
        precondition(hint(required, selected: nil)?.account == profile.id)
        precondition(hint(["missing"], selected: profile.id)?.match == .missing)
        precondition(hint([], selected: profile.id)?.match == .unconfirmed)
        let mixed = IPAMetadata(path: files[2].path, status: .encrypted, name: nil, bundleID: nil, version: nil,
                                build: nil, bytes: nil, icon: nil, selectorIDs: ["A","B"], selectorScanComplete: true)
        let partial = IPAModelHint.resolve(mixed, profiles: [profile], selected: profile.id,
                                           selectors: [profile.id: ["A"]], states: [profile.id: .valid])
        precondition(partial?.match == .partial && partial?.account == nil)
        print("PASS  Verification model status is independent of matching words in the localized message")
    }

    private static func deviceIPALibrary(_ root: URL) async throws {
        try Core.privateDirectory(root)
        let profile = Profile(id: UUID(), name: "Test")
        let requirement = "11111111:00000001"
        let selectors: [UUID: Set<String>] = [profile.id: [requirement]]
        func classify(_ metadata: IPAMetadata, target: AirFairProvider = .i4,
                      indexed: Bool = true, checking: Bool = false) -> DeviceIPAState {
            let known = indexed ? selectors : [:]
            let resolution = C1F2ModelResolution.resolve(metadata: metadata, target: target, root: root,
                profiles: [profile], selected: profile.id, selectors: known,
                states: [profile.id: checking ? .checking : .valid], selectedModelReady: !checking)
            return .classify(metadata, resolution: resolution, selectors: known, checking: checking)
        }
        let names = ["A.ipa", "B.ipa", "C.ipa", "D.a775.ipa", "E.ipa", "F.ipa", "G.ipa", "H.ipa"]
        let files = names.map { root.appendingPathComponent($0).standardizedFileURL }
        let ids = [IPAMetadata.a775SelectorID, IPAMetadata.c1f2SelectorID, requirement, "22222222:00000001",
                   IPAMetadata.a775SelectorID, requirement, requirement]
        let kinds: [IPAEncryptionStatus] = [.encrypted, .encrypted, .encrypted, .encrypted, .clear, .unknown, .encrypted]
        var entries: [URL: IPAStatusEntry] = [:]
        var observed: [URL: IPAFileFact] = [:]
        for (offset, file) in files.enumerated() {
            try Data([UInt8(offset)]).write(to: file)
            let fact = IPAFileFact.read(file)
            observed[file] = fact
            if offset == ids.count { continue }
            let metadata = IPAMetadata(path: file.path, status: kinds[offset], name: offset < 3 ? "Reader" : "Notes",
                bundleID: "app.sample.id\(offset)", version: nil, build: nil, bytes: 1, icon: nil,
                selectorIDs: [ids[offset]], selectorScanComplete: offset != 6)
            entries[file] = IPAStatusEntry(stamp: fact.stamp!, metadata: metadata, icon: nil)
        }

        verifyLibraryPresentation(files, entries, observed)
        var library = DeviceIPALibraryState()
        func results(_ target: AirFairProvider = .i4, finished: Bool = false) -> DeviceIPAResults {
            DeviceIPAResults(files: files, statuses: entries, observed: observed, finished: finished,
                             library: library, classify: { classify($0, target: target) })
        }
        let all = results()
        precondition(DeviceIPAFilter.allCases == [.all, .matched, .convertible])
        precondition(all.counts == [.all: 8, .matched: 1, .convertible: 2])
        precondition(all.rows.map(\.state) == [.matched(.i4), .cross(.threeU, .i4), .model("Test"),
            .missingModel, .clear, .unknown, .candidate("Test"), .reading])
        precondition(results(finished: true).rows.last?.state == .unreadable)
        precondition(classify(entries[files[2]]!.metadata, indexed: false) == .candidate("Test"))
        precondition(classify(entries[files[2]]!.metadata, checking: true) == .checkingModel)
        precondition(!DeviceIPAState.unknown.canAttempt && !DeviceIPAState.missingModel.canAttempt)
        library.filter = .matched
        let selected = DeviceIPASelection(url: files[0], stamp: observed[files[0]]!.stamp!)
        precondition(results().includes(selected) && !results(.threeU).includes(selected))
        precondition(results().rows.map(\.id) == [files[0]])
        precondition(results(.threeU).rows.map(\.id) == [files[1]])
        library.filter = .convertible
        precondition(results(.threeU).rows.map(\.id) == [files[0], files[2]])
        precondition(results(.threeU).rows.first?.state == .cross(.i4, .threeU))
        print("PASS  Device status follows the chosen target and distinguishes exact, tentative, missing and unreadable files")

        library.query = " reader "
        precondition(results().counts == [.all: 3, .matched: 1, .convertible: 2])
        precondition(results().rows.map(\.id) == [files[1], files[2]])
        library.query = "id1"
        precondition(results().rows.map(\.id) == [files[1]])
        library.query = ".a775."
        precondition(results().rows.isEmpty && results().counts == [.all: 1])
        library.filter = .all
        precondition(results().rows.map(\.id) == [files[3]])
        library.query = ""
        var union = Set<URL>()
        for filter in DeviceIPAFilter.allCases where filter != .all {
            library.filter = filter
            let visible = results().rows.map(\.id)
            precondition(visible.count == all.counts[filter] && union.isDisjoint(with: visible))
            union.formUnion(visible)
        }
        precondition(union == Set(files.prefix(3)))
        print("PASS  Device filters keep unconfirmed files in All and count matches independently of filenames")

        for filter in DeviceIPAFilter.allCases {
            library = DeviceIPALibraryState(query: filter == .all ? "notes" : "reader", filter: filter)
            let original = library
            let visible = results().rows.map(\.id)
            library.toggleBatch()
            precondition(library.batch?.files.isEmpty == true && !visible.isEmpty)
            precondition(results().available.files == visible && results().rows.map(\.id) == visible)
            library.batch = results().available
            library.toggleBatch()
            precondition(library == original && results().rows.map(\.id) == visible)
        }
        print("PASS  Multi-select and Done preserve the active device filter and search and clear checkmarks")

        library = DeviceIPALibraryState(filter: .convertible, batch: IPASelection())
        library.batch = results().available
        precondition(library.batch?.files == [files[1], files[2]])
        let before = library.batch!
        library.query = "id2"
        let narrowed = results().available
        precondition(!before.isContained(in: narrowed))
        library.restrictBatch(to: results().allAvailable)
        precondition(library.batch == before)
        library.toggleAll(narrowed)
        precondition(library.batch?.files == [files[1]])
        library.toggleAll(narrowed)
        precondition(library.batch == before)
        library.query = "no-such-ipa"
        precondition(!before.isContained(in: results().available))
        library.restrictBatch(to: results().allAvailable)
        precondition(library.batch == before)
        library.query = ""
        precondition(before.isContained(in: results().available))
        library.toggleAll(results().available)
        precondition(library.batch?.files.isEmpty == true)
        library.toggle(files[1], stamp: observed[files[1]]!.stamp!)
        library.toggle(files[2], stamp: observed[files[2]]!.stamp!)
        precondition(library.batch == before && TrashSelection.device(before) != .decrypt(before))
        print("PASS  Device batch retains hidden selections, limits select-all to visible files and blocks trash until revealed")

        let facts = await before.checkedFacts()
        var checked = before
        precondition(!checked.discardChanged(facts))
        try Data("replaced".utf8).write(to: files[1], options: .atomic)
        let changed = await before.checkedFacts()
        precondition(checked.discardChanged(changed) && checked.files == [files[2]])
        observed[files[1]] = changed[files[1]]
        let updated = results().available
        precondition(!before.isContained(in: updated))
        library.query = "id2"
        library.restrictBatch(to: results().allAvailable)
        library.query = ""
        precondition(library.batch == checked)
        library.filter = .all
        precondition(results(finished: true).rows[1].state == .unreadable)
        observed[files[7]] = .denied
        precondition(results().available.stamps[files[7]] == nil)
        var moved: [URL] = []
        let outcome = Core.recycleIPAs(before.files, expected: before.expected) { moved.append($0) }
        precondition(moved == [files[2]] && outcome.removed == [files[2].path] && outcome.failures.count == 1)
        precondition(try! Data(contentsOf: files[1]) == Data("replaced".utf8))
        print("PASS  Device batch trash ignores replaced files before and after confirmation and rejects stale metadata")
    }

    private static func permasignModelResolution(_ root: URL) {
        let a = Profile(id: UUID(), name: "AccountA"), b = Profile(id: UUID(), name: "AccountB")
        func meta(_ status: IPAEncryptionStatus = .encrypted, selectors: [String]? = ["11111111:00000001"],
                  complete: Bool? = true) -> IPAMetadata {
            IPAMetadata(path: "/tmp/app.ipa", status: status, name: "App", bundleID: "org.demo.app",
                        version: "1.0", build: "1", bytes: 10, icon: nil, selectorIDs: selectors,
                        selectorScanComplete: complete)
        }
        // Proven selector mismatch must not falsely claim the selected account's valid model matches.
        let mismatch = C1F2ModelResolution.resolve(
            metadata: meta(selectors: ["99999999:00000001"]),
            target: .i4,
            root: root,
            profiles: [a, b],
            selected: a.id,
            selectors: [a.id: ["11111111:00000001"], b.id: ["22222222:00000001"]],
            states: [a.id: .valid, b.id: .valid],
            selectedModelReady: true
        )
        if case .missingModel = mismatch {} else { preconditionFailure("mismatched model falsely accepted") }

        // If selected account is a proven mismatch and another valid model lacks selector metadata, pick the unindexed one.
        let unindexedFallback = C1F2ModelResolution.resolve(
            metadata: meta(selectors: ["99999999:00000001"]),
            target: .i4,
            root: root,
            profiles: [a, b],
            selected: a.id,
            selectors: [a.id: ["11111111:00000001"]],
            states: [a.id: .valid, b.id: .valid],
            selectedModelReady: true
        )
        precondition(unindexedFallback == .model(directory: root.appendingPathComponent("Models/\(b.id.uuidString)"),
                                                 accountID: b.id, profileName: "AccountB"))

        // Exact selector match prefers matching account even when another account is selected.
        let matched = C1F2ModelResolution.resolve(
            metadata: meta(selectors: ["22222222:00000001"]),
            target: .i4,
            root: root,
            profiles: [a, b],
            selected: a.id,
            selectors: [a.id: ["11111111:00000001"], b.id: ["22222222:00000001", "33333333:00000001"]],
            states: [a.id: .valid, b.id: .valid],
            selectedModelReady: true
        )
        precondition(matched == .model(directory: root.appendingPathComponent("Models/\(b.id.uuidString)"),
                                       accountID: b.id, profileName: "AccountB"))

        // Builtin a775 <-> c1f2 cross-conversion and already-target recognition remain intact.
        precondition(C1F2ModelResolution.resolve(
            metadata: meta(selectors: [IPAMetadata.a775SelectorID]),
            target: .i4, root: root, profiles: [], selected: nil, selectors: [:], states: [:], selectedModelReady: false
        ) == .alreadyTarget(.i4))
        precondition(C1F2ModelResolution.resolve(
            metadata: meta(selectors: [IPAMetadata.c1f2SelectorID]),
            target: .i4, root: root, profiles: [], selected: nil, selectors: [:], states: [:], selectedModelReady: false
        ) == .builtinCrossConvert(from: .threeU, to: .i4))
        print("PASS  09 Permasign model resolution rejects proven selector mismatches while preserving cross-conversion")
    }

    @MainActor private static func accountDeletionWithDamagedReports(_ root: URL) throws {
        let fm = FileManager.default
        try Core.privateDirectory(root)
        let store = Store(root: root, modelTool: URL(fileURLWithPath: "/nonexistent"))
        let first = store.add("ProfileOne", requestedAppleID: "one@example.invalid")!
        let second = store.add("ProfileTwo", requestedAppleID: "two@example.invalid")!
        try store.bindIdentity(first.id, email: "one@example.invalid")
        try store.bindIdentity(second.id, email: "two@example.invalid")

        for profile in [first, second] {
            let sessionDir = root.appendingPathComponent("Sessions/\(profile.id.uuidString.lowercased())")
            try Core.privateDirectory(sessionDir)
            try Data("encrypted-session-fixture".utf8).write(to: sessionDir.appendingPathComponent("session-v1.enc"))
            try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                  ofItemAtPath: sessionDir.appendingPathComponent("session-v1.enc").path)
            precondition(Core.sessionAvailability(accountID: profile.id, root: root, hasLegacyKeychainSession: { _ in false }) == .saved)
        }

        let reportsDir = root.appendingPathComponent("Reports")
        try Core.privateDirectory(reportsDir)
        let truncatedReport = reportsDir.appendingPathComponent("00-truncated.json")
        let truncatedBytes = Data(#"{"account_profile_id":"#.utf8)
        try truncatedBytes.write(to: truncatedReport)
        let firstOwnedLegacy = reportsDir.appendingPathComponent("01-first.json")
        try Core.writeJSON(["account_profile_id": first.id.uuidString, "output": ["path": "/tmp/one.ipa"]], to: firstOwnedLegacy)
        let secondOwnedLegacy = reportsDir.appendingPathComponent("02-second.json")
        try Core.writeJSON(["account_profile_id": second.id.uuidString, "output": ["path": "/tmp/two.ipa"]], to: secondOwnedLegacy)
        let unassignedLegacy = reportsDir.appendingPathComponent("03-unassigned.json")
        try Core.writeJSON(["oracle": ["model_sha256": "deadbeef"]], to: unassignedLegacy)

        // 1. A blocking preflight failure (colliding report target or symlinked session dir) must fail BEFORE credential revocation,
        // leaving both the profile and its saved login session completely intact and usable.
        let collidingDestDir = reportsDir.appendingPathComponent(first.id.uuidString)
        try Core.privateDirectory(collidingDestDir)
        try Core.writeJSON(["existing": true], to: collidingDestDir.appendingPathComponent("01-first.json"))
        do {
            _ = try Core.preflightAccountDeletion(first.id, root: root)
            preconditionFailure("colliding report migration should block preflight before revocation")
        } catch is DeskError {}
        store.selected = first.id
        precondition(store.canUseSelected && store.selectedProfile?.deletionPending != true)
        precondition(Core.sessionAvailability(accountID: first.id, root: root, hasLegacyKeychainSession: { _ in false }) == .saved)
        try fm.removeItem(at: collidingDestDir)

        // External registry modification must also block store.preflightWrite() before revocation.
        let registryURL = root.appendingPathComponent("profiles.json")
        let savedRegistry = try Data(contentsOf: registryURL)
        try (savedRegistry + Data(" ".utf8)).write(to: registryURL)
        do {
            try store.preflightWrite()
            preconditionFailure("modified profiles.json should block preflightWrite before revocation")
        } catch is DeskError {}
        try savedRegistry.write(to: registryURL)
        try store.preflightWrite()

        // 2. With a shared truncated legacy report in Reports/, preflight succeeds with a damaged-report warning for BOTH accounts,
        // and post-revocation cleanup completes cleanly for both accounts while preserving the damaged & unassigned reports.
        for account in [first, second] {
            store.selected = account.id
            try store.preflightWrite()
            let preflight = try Core.preflightAccountDeletion(account.id, root: root)
            precondition(preflight.reports.damaged.map(\.lastPathComponent) == ["00-truncated.json"])
            precondition(preflight.warning?.contains("00-truncated.json") == true)
            try store.markDeleting(account.id)
            try Core.removeAccountData(account.id, root: root)
            try store.remove(account)
            precondition(!store.profiles.contains(where: { $0.id == account.id }))
            precondition(!fm.fileExists(atPath: root.appendingPathComponent("Sessions/\(account.id.uuidString.lowercased())").path))
            precondition(!fm.fileExists(atPath: root.appendingPathComponent("Models/\(account.id.uuidString)").path))
            precondition(!fm.fileExists(atPath: reportsDir.appendingPathComponent(account.id.uuidString).path))
        }
        precondition(!fm.fileExists(atPath: firstOwnedLegacy.path) && !fm.fileExists(atPath: secondOwnedLegacy.path))
        precondition(try! Data(contentsOf: truncatedReport) == truncatedBytes)
        precondition(fm.fileExists(atPath: unassignedLegacy.path))
        print("PASS  10 Account deletion preflights blocking errors before revocation and isolates shared damaged legacy reports")
    }

    @MainActor private static func deviceIdentifierPrivacyAndMigration(_ root: URL) throws {
        try Core.privateDirectory(root)
        let suite = "local.unfairplay.device-privacy." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let legacyUDID = "00008150-AABBCCDDEEFF0011"
        let canonicalLegacy = "00008150aabbccddeeff0011"
        let freshUDID = "00008150-1122334455667788"
        let canonicalFresh = "000081501122334455667788"
        func unsaltedSHA256(_ value: String) -> String {
            SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
        }

        // Seed legacy plaintext UDID preference arrays for both providers.
        defaults.set([legacyUDID], forKey: DeviceScanner.legacySyncedDefaultsKey(for: .i4))
        defaults.set([canonicalLegacy], forKey: DeviceScanner.legacySyncedDefaultsKey(for: .threeU))

        let scanner = DeviceScanner(root: root, defaults: defaults) { .success([]) }
        let keyURL = root.appendingPathComponent("device-privacy-v1.key")
        let keyStamp = try Core.fileStamp(keyURL)!
        precondition(keyStamp.mode & S_IFMT == S_IFREG && keyStamp.mode & 0o777 == 0o600 && keyStamp.size == 32)

        // Legacy plaintext keys must be removed after verified migration to HMAC tokens.
        precondition(defaults.object(forKey: DeviceScanner.legacySyncedDefaultsKey(for: .i4)) == nil)
        precondition(defaults.object(forKey: DeviceScanner.legacySyncedDefaultsKey(for: .threeU)) == nil)

        let legacyDevice = ConnectedIOSDevice(
            udid: legacyUDID, name: "iPhone", productType: "iPhone17,1", productVersion: "26.0",
            buildVersion: nil, connection: "USB", paired: true, airfairSynced: false, airfairStatus: "unknown", statusHint: nil
        )
        precondition(scanner.airFairState(for: legacyDevice, provider: .i4) == .unknown(previouslySynced: true))
        precondition(scanner.airFairState(for: legacyDevice, provider: .threeU) == .unknown(previouslySynced: true))

        scanner.markSynced(freshUDID, provider: .i4)
        let freshDevice = ConnectedIOSDevice(
            udid: freshUDID, name: "iPad", productType: "iPad16,1", productVersion: "26.0",
            buildVersion: nil, connection: "Wi-Fi", paired: true, airfairSynced: false, airfairStatus: "unknown", statusHint: nil
        )
        precondition(scanner.airFairState(for: freshDevice, provider: .i4) == .unknown(previouslySynced: true))
        precondition(scanner.airFairState(for: freshDevice, provider: .threeU) == .unknown(previouslySynced: false))

        // Reopen with a second scanner instance to verify persistence across restarts and zero raw/unsalted UDID leakage.
        let reopened = DeviceScanner(root: root, defaults: defaults) { .success([]) }
        precondition(reopened.airFairState(for: legacyDevice, provider: .i4) == .unknown(previouslySynced: true))
        precondition(reopened.airFairState(for: freshDevice, provider: .i4) == .unknown(previouslySynced: true))

        let dump = String(describing: defaults.dictionaryRepresentation()).lowercased()
        for forbidden in ["00008150", "aabbccddeeff0011", "1122334455667788",
                          unsaltedSHA256(canonicalLegacy), unsaltedSHA256(canonicalFresh)] {
            precondition(!dump.contains(forbidden), "UserDefaults leaked device identifier fragment: \(forbidden)")
        }
        let storedI4 = defaults.stringArray(forKey: DeviceScanner.tokenDefaultsKey(for: .i4)) ?? []
        precondition(storedI4.count == 2 && storedI4.allSatisfy { $0.hasPrefix("hmac-v1:") })

        // Corrupted key file must not be overwritten and must not delete unmigrated legacy keys.
        let brokenRoot = root.appendingPathComponent("corrupted-key")
        try Core.privateDirectory(brokenRoot)
        let brokenKey = brokenRoot.appendingPathComponent("device-privacy-v1.key")
        try Data("short".utf8).write(to: brokenKey)
        let brokenSuite = "local.unfairplay.device-privacy-broken." + UUID().uuidString
        let brokenDefaults = UserDefaults(suiteName: brokenSuite)!
        defer { brokenDefaults.removePersistentDomain(forName: brokenSuite) }
        brokenDefaults.set([legacyUDID], forKey: DeviceScanner.legacySyncedDefaultsKey(for: .i4))
        let fallbackScanner = DeviceScanner(root: brokenRoot, defaults: brokenDefaults) { .success([]) }
        precondition(try! Data(contentsOf: brokenKey) == Data("short".utf8))
        precondition(brokenDefaults.stringArray(forKey: DeviceScanner.legacySyncedDefaultsKey(for: .i4)) == [legacyUDID])
        precondition(fallbackScanner.airFairState(for: legacyDevice, provider: .i4) == .unknown(previouslySynced: true))
        print("PASS  11 Synced device preferences migrate to 0600 HMAC tokens and remove legacy plaintext UDIDs")
    }

    private static func parentDirectoryIdentityPinning(_ root: URL) throws {
        let fm = FileManager.default
        try Core.privateDirectory(root)

        // 1. Same-path folder rename + recreation must reject committing into the replacement folder.
        let chosenFolder = root.appendingPathComponent("chosen")
        let renamedFolder = root.appendingPathComponent("chosen-original")
        let stageSource = root.appendingPathComponent("staged.ipa")
        try Core.privateDirectory(chosenFolder)
        try Data("staged-payload".utf8).write(to: stageSource)
        let target = try Core.OutputTarget(chosenFolder.appendingPathComponent("NewApp.ipa"))
        try fm.moveItem(at: chosenFolder, to: renamedFolder)
        try Core.privateDirectory(chosenFolder)
        do {
            _ = try target.publishFile(stageSource)
            preconditionFailure("published into a replacement folder with a different inode")
        } catch is DeskError {}
        precondition(fm.fileExists(atPath: stageSource.path))
        precondition(!fm.fileExists(atPath: chosenFolder.appendingPathComponent("NewApp.ipa").path))

        // 2. Symlinked default download directory retargeted from A to B during download + versioned auto-rename must also fail closed.
        let dirA = root.appendingPathComponent("dirA")
        let dirB = root.appendingPathComponent("dirB")
        let link = root.appendingPathComponent("download-link")
        try Core.privateDirectory(dirA)
        try Core.privateDirectory(dirB)
        try fm.createSymbolicLink(at: link, withDestinationURL: dirA)

        let initial = try DownloadedIPA.unusedTarget(named: "Demo_1.0.ipa", in: link)
        let stage = try WorkStage.create(beside: initial.url, root: root.appendingPathComponent("store-root"))
        defer { try? stage.cleanup() }
        try Data("downloaded-ipa".utf8).write(to: stage.ipa)

        try fm.removeItem(at: link)
        try fm.createSymbolicLink(at: link, withDestinationURL: dirB)

        let finalTarget = DownloadedIPA.finalTarget(initial: initial, suggestedName: "Demo_1.1.ipa")
        precondition(finalTarget.parent == initial.parent)
        do {
            _ = try finalTarget.publishFile(stage.ipa, forbidding: [stage.directory])
            preconditionFailure("published into retargeted symlink folder B")
        } catch is DeskError {}
        precondition(fm.fileExists(atPath: stage.ipa.path))
        precondition(try! fm.contentsOfDirectory(atPath: dirB.path).isEmpty)

        // Recovering to an explicitly confirmed location in dirB succeeds and survives stage.cleanup().
        let recovered = finalTarget.recover(forbidding: [stage.directory], decide: {
            .choose(dirB.appendingPathComponent("Demo_1.1.ipa"))
        }, invalid: { error in
            preconditionFailure("unexpected invalid target: \(error)")
        })!
        let pub = try recovered.publishFile(stage.ipa, forbidding: [stage.directory])
        precondition(pub.verifiedStamp() != nil)
        try stage.cleanup()
        precondition(try! Data(contentsOf: dirB.appendingPathComponent("Demo_1.1.ipa")) == Data("downloaded-ipa".utf8))
        print("PASS  12 Parent directory identity pinned across same-path folder replacement, symlink retargeting and versioned auto-rename")
    }

    private static func workDirectorySaveRejection(_ root: URL) throws {
        let fm = FileManager.default
        let workspace = root.appendingPathComponent("downloads")
        let storeRoot = root.appendingPathComponent("store")
        try Core.privateDirectory(workspace)
        try Core.privateDirectory(storeRoot)

        let intended = workspace.appendingPathComponent("App.ipa")
        try Data("occupying-file".utf8).write(to: intended)
        let initial = try Core.OutputTarget(workspace.appendingPathComponent("Conflict.ipa"))
        try Data("appeared-later".utf8).write(to: initial.url)

        let stage = try WorkStage.create(beside: initial.url, root: storeRoot)
        try Data("precious-result".utf8).write(to: stage.ipa)
        let nestedInStage = stage.directory.appendingPathComponent("nested")
        try Core.privateDirectory(nestedInStage)
        let symlinkToStage = workspace.appendingPathComponent("visible-shortcut")
        try fm.createSymbolicLink(at: symlinkToStage, withDestinationURL: stage.directory)

        // Direct OutputTarget creation inside .unfairplay-work-* or via symlink must fail.
        for bad in [
            stage.directory.appendingPathComponent("saved.ipa"),
            nestedInStage.appendingPathComponent("saved.ipa"),
            symlinkToStage.appendingPathComponent("saved.ipa")
        ] {
            do {
                _ = try Core.OutputTarget(bad, forbidding: [stage.directory])
                preconditionFailure("accepted forbidden work directory path: \(bad.path)")
            } catch is DeskError {}
        }

        // Recovery dialog must reject all work-directory paths (direct, nested, symlinked) and preserve staged output until a safe location is chosen.
        let safeOutput = workspace.appendingPathComponent("RecoveredOutside.ipa")
        var step = 0
        var rejectedCount = 0
        let chosen = initial.recover(protecting: intended, forbidding: [stage.directory], decide: {
            step += 1
            switch step {
            case 1: return .choose(stage.directory.appendingPathComponent("saved.ipa"))
            case 2: return .choose(nestedInStage.appendingPathComponent("saved.ipa"))
            case 3: return .choose(symlinkToStage.appendingPathComponent("saved.ipa"))
            case 4: return .choose(safeOutput)
            default: preconditionFailure("unexpected recovery prompt")
            }
        }, invalid: { _ in rejectedCount += 1 })
        precondition(rejectedCount == 3 && chosen?.url == safeOutput)
        let publication = try chosen!.publishFile(stage.ipa, protecting: intended, forbidding: [stage.directory])
        precondition(publication.verifiedStamp() != nil)
        try stage.cleanup()
        precondition(!fm.fileExists(atPath: stage.directory.path))
        precondition(publication.verifiedStamp() != nil)
        precondition(try! Data(contentsOf: safeOutput) == Data("precious-result".utf8))
        print("PASS  13 Save As rejects current work directory, subdirectories and symlinks, preserving output across stage cleanup")
    }

    @MainActor private static func batchSaveConflictRecovery(_ root: URL) async throws {
        let fm = FileManager.default
        let inputDir = root.appendingPathComponent("inputs")
        let outputDir = root.appendingPathComponent("outputs")
        let recoveryDir = root.appendingPathComponent("recovered")
        let storeRoot = root.appendingPathComponent("store")
        for dir in [inputDir, outputDir, recoveryDir, storeRoot] {
            try Core.privateDirectory(dir)
        }

        let inputs = try (1...3).map { idx -> URL in
            let url = inputDir.appendingPathComponent("App\(idx).ipa")
            try Data("encrypted-\(idx)".utf8).write(to: url)
            return url
        }
        let dirStamp = Core.DirectoryStamp(outputDir)!
        var deferred: [Core.DeferredBatchSaveItem] = []
        var savedOutputs: [URL] = []

        for (index, input) in inputs.enumerated() {
            let outURL = outputDir.appendingPathComponent("App\(index + 1).decrypted.ipa")
            let target = try Core.OutputTarget(outURL, pinnedParent: dirStamp)
            let stage = try WorkStage.create(beside: target.url, root: storeRoot)
            try Data("decrypted-\(index + 1)".utf8).write(to: stage.ipa)
            if index == 1 {
                // Simulate mid-batch filename occupation on item 2.
                try Data("preexisting-do-not-overwrite".utf8).write(to: outURL)
            }
            do {
                let pub = try target.publishFile(stage.ipa, protecting: input, forbidding: [stage.directory])
                savedOutputs.append(pub.url)
                try stage.cleanup()
            } catch {
                deferred.append(Core.DeferredBatchSaveItem(
                    input: input, stage: stage, failedTarget: target, lastError: error.localizedDescription
                ))
            }
        }

        // Item 1 and Item 3 succeeded uninterrupted; Item 2's preexisting file is intact and Item 2's stage.ipa is still preserved!
        precondition(savedOutputs.count == 2 && deferred.count == 1)
        precondition(try! Data(contentsOf: outputDir.appendingPathComponent("App1.decrypted.ipa")) == Data("decrypted-1".utf8))
        precondition(try! Data(contentsOf: outputDir.appendingPathComponent("App2.decrypted.ipa")) == Data("preexisting-do-not-overwrite".utf8))
        precondition(try! Data(contentsOf: outputDir.appendingPathComponent("App3.decrypted.ipa")) == Data("decrypted-3".utf8))
        precondition(fm.fileExists(atPath: deferred[0].stage.ipa.path))

        var promptCount = 0
        var invalidCount = 0
        let deferredStageDir = deferred[0].stage.directory
        let deferredRegistry = deferred[0].stage.registry
        let outcome = await Core.recoverDeferredBatchSaves(
            deferred,
            resolveTarget: { itemInput, folder, pinned in
                let stem = itemInput.deletingPathExtension().lastPathComponent
                return try Core.OutputTarget(folder.appendingPathComponent("\(stem).decrypted.ipa"), pinnedParent: pinned)
            },
            commitSave: { target, stagedIPA, itemInput, forbidden, expectedSource in
                Result { try target.publishFile(stagedIPA, protecting: itemInput, forbidding: forbidden, expectedSource: expectedSource) }
            },
            decide: { remaining in
                precondition(remaining.count == 1)
                promptCount += 1
                switch promptCount {
                case 1: return .chooseDirectory(nil)
                case 2: return .chooseDirectory(deferredStageDir)
                case 3: return .retryOriginal
                case 4: return .chooseDirectory(recoveryDir)
                default: preconditionFailure("unexpected batch recovery prompt")
                }
            },
            invalid: { _ in invalidCount += 1 }
        )
        precondition(promptCount == 4 && invalidCount == 2)
        precondition(outcome.saved.count == 1 && outcome.abandoned.isEmpty && outcome.cleanupFailures.isEmpty)
        precondition(try! Data(contentsOf: outputDir.appendingPathComponent("App2.decrypted.ipa")) == Data("preexisting-do-not-overwrite".utf8))
        precondition(try! Data(contentsOf: recoveryDir.appendingPathComponent("App2.decrypted.ipa")) == Data("decrypted-2".utf8))
        precondition(!fm.fileExists(atPath: deferredStageDir.path) && !fm.fileExists(atPath: deferredRegistry.path))

        // Verify explicit abandonment cleans up deferred WorkStage and leaves no orphan job.
        let abandonTarget = try Core.OutputTarget(outputDir.appendingPathComponent("App2.decrypted.ipa"))
        let abandonStage = try WorkStage.create(beside: abandonTarget.url, root: storeRoot)
        try Data("abandoned-payload".utf8).write(to: abandonStage.ipa)
        let abandonOutcome = await Core.recoverDeferredBatchSaves(
            [Core.DeferredBatchSaveItem(input: inputs[1], stage: abandonStage, failedTarget: abandonTarget, lastError: "occupied")],
            resolveTarget: { _, folder, pinned in try Core.OutputTarget(folder.appendingPathComponent("unused.ipa"), pinnedParent: pinned) },
            commitSave: { target, staged, input, forbidden, expectedSource in
                Result { try target.publishFile(staged, protecting: input, forbidding: forbidden, expectedSource: expectedSource) }
            },
            decide: { _ in .abandon },
            invalid: { _ in preconditionFailure("abandon must not report invalid") }
        )
        precondition(abandonOutcome.abandoned.count == 1 && abandonOutcome.saved.isEmpty)
        precondition(!fm.fileExists(atPath: abandonStage.directory.path) && !fm.fileExists(atPath: abandonStage.registry.path))
        print("PASS  14 Batch save conflicts keep siblings running, protect existing files and recover or abandon cleanly at batch end")
    }

    private static func diagnosticExportPermissionsAndSnapshot(_ root: URL) throws {
        let fm = FileManager.default
        try Core.privateDirectory(root)
        let oldMask = Darwin.umask(0o022)
        defer { _ = Darwin.umask(oldMask) }

        // 1. Exclusive 0600 temporary file even under umask 022.
        let dest = root.appendingPathComponent("UnfairPlay-diagnostic.txt")
        let confirmedTarget = try Core.OutputTarget(dest)
        var observedTempMode: mode_t = 0
        var observedTempURL: URL?
        try Core.exportDiagnosticData(Data("sanitized-report".utf8), to: confirmedTarget) { temp in
            observedTempURL = temp
            let stamp = try Core.fileStamp(temp)!
            observedTempMode = stamp.mode & 0o777
        }
        precondition(observedTempMode == 0o600)
        if let observedTempURL {
            precondition(!fm.fileExists(atPath: observedTempURL.path))
        }
        let finalStamp = try Core.fileStamp(dest)!
        precondition(finalStamp.mode & 0o777 == 0o600)
        precondition(try! Data(contentsOf: dest) == Data("sanitized-report".utf8))

        // 2. File appearing between panel confirmation (OutputTarget init) and commit must NOT be overwritten.
        let racedDest = root.appendingPathComponent("raced-diagnostic.txt")
        let racedTarget = try Core.OutputTarget(racedDest)
        var racedTemp: URL?
        do {
            try Core.exportDiagnosticData(Data("new-report".utf8), to: racedTarget) { temp in
                racedTemp = temp
                precondition((try! Core.fileStamp(temp)!.mode & 0o777) == 0o600)
                try Data("appeared-after-panel".utf8).write(to: racedDest)
            }
            preconditionFailure("overwrote file created after panel confirmation")
        } catch is DeskError {}
        if let racedTemp {
            precondition(!fm.fileExists(atPath: racedTemp.path))
        }
        precondition(try! Data(contentsOf: racedDest) == Data("appeared-after-panel".utf8))

        // 3. Mid-way failure before commit cleans up the private temporary file.
        let failedDest = root.appendingPathComponent("failed-diagnostic.txt")
        let failedTarget = try Core.OutputTarget(failedDest)
        var failedTemp: URL?
        do {
            try Core.exportDiagnosticData(Data("aborted".utf8), to: failedTarget) { temp in
                failedTemp = temp
                throw DeskError("synthetic mid-export failure")
            }
            preconditionFailure("expected mid-export error")
        } catch is DeskError {}
        if let failedTemp {
            precondition(!fm.fileExists(atPath: failedTemp.path))
        }
        precondition(!fm.fileExists(atPath: failedDest.path))
        print("PASS  15 Diagnostic export creates 0600 temp files under umask 022, cleans up failures and protects post-confirmation files")
    }

    @MainActor private static var testMuxChanges: PassthroughSubject<Void, Never>?

    @MainActor private static func usbmuxReconnectClearsOfflineWiFiDevice() async throws {
        // Use kernel AF_UNIX socketpairs per connection attempt so both sandboxed and unsandboxed test runs work identically.
        let acceptedServers = OSAllocatedUnfairLock(initialState: [Int32]())
        defer {
            let fds = acceptedServers.withLock { state -> [Int32] in
                let copy = state
                state.removeAll()
                return copy
            }
            for fd in fds where fd >= 0 { Darwin.close(fd) }
        }

        func waitAndVerifyListen(index: Int) async -> Int32 {
            var serverFD: Int32 = -1
            for _ in 0..<200 {
                if let found = acceptedServers.withLock({ $0.count > index ? $0[index] : nil }) {
                    serverFD = found
                    break
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
            precondition(serverFD >= 0, "timed out waiting for Listen connection \(index)")
            let fd = serverFD
            await Task.detached {
                var one: Int32 = 1
                _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
                var hdr = Data(count: 16)
                let n = hdr.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!, 16) }
                precondition(n == 16)
                let total = hdr.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self)) }
                let requestTag = hdr.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 12, as: UInt32.self)) }
                var body = Data(count: Int(total - 16))
                let bn = body.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!, $0.count) }
                precondition(bn == body.count)
                let plist = (try! PropertyListSerialization.propertyList(from: body, options: [], format: nil)) as! [String: Any]
                precondition(plist["MessageType"] as? String == "Listen")
                let replyBody = try! PropertyListSerialization.data(
                    fromPropertyList: ["MessageType": "Result", "Number": 0], format: .xml, options: 0
                )
                var replyHdr = Data(count: 16)
                replyHdr.withUnsafeMutableBytes { raw in
                    raw.storeBytes(of: UInt32(16 + replyBody.count).littleEndian, toByteOffset: 0, as: UInt32.self)
                    raw.storeBytes(of: UInt32(1).littleEndian, toByteOffset: 4, as: UInt32.self)
                    raw.storeBytes(of: UInt32(8).littleEndian, toByteOffset: 8, as: UInt32.self)
                    raw.storeBytes(of: requestTag.littleEndian, toByteOffset: 12, as: UInt32.self)
                }
                let packet = replyHdr + replyBody
                _ = packet.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, packet.count) }
            }.value
            return fd
        }

        let wifiDevice = ConnectedIOSDevice(
            udid: "00008150-9988776655443322", name: "Wi-Fi iPhone", productType: "iPhone17,1",
            productVersion: "26.0", buildVersion: nil, connection: "Wi-Fi",
            paired: true, airfairSynced: true, airfairStatus: "synced", statusHint: nil
        )
        let currentDevices = OSAllocatedUnfairLock(initialState: [wifiDevice])
        var scanCount = 0
        let tempSuite = "local.unfairplay.mux-reconnect." + UUID().uuidString
        let tempDefaults = UserDefaults(suiteName: tempSuite)!
        defer { tempDefaults.removePersistentDomain(forName: tempSuite) }
        let tempPrivacyRoot = FileManager.default.temporaryDirectory.appendingPathComponent("ufp-mux-priv-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempPrivacyRoot) }
        let scanner = DeviceScanner(root: tempPrivacyRoot, defaults: tempDefaults) {
            scanCount += 1
            return .success(currentDevices.withLock { $0 })
        }

        let changes = PassthroughSubject<Void, Never>()
        Self.testMuxChanges = changes
        defer { Self.testMuxChanges = nil }
        let startedAt = ProcessInfo.processInfo.systemUptime
        let sawReconnect = OSAllocatedUnfairLock(initialState: false)
        let stream = USBMuxEventStream(connectSocket: {
            var pair: [Int32] = [-1, -1]
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { return nil }
            let serverEnd = pair[0], clientEnd = pair[1]
            acceptedServers.withLock { $0.append(serverEnd) }
            return clientEnd
        }, initialBackoff: 0.05, maxBackoff: 0.15) { event in
            if event == "Reconnected" {
                sawReconnect.withLock { $0 = true }
            } else if event == "Attached" && !sawReconnect.withLock({ $0 })
                        && (ProcessInfo.processInfo.systemUptime - startedAt) < 0.15 {
                return
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    DesktopRegression.testMuxChanges?.send()
                }
            }
        }
        defer { stream.stop() }

        scanner.startMonitoring(changes.eraseToAnyPublisher())
        let firstServer = await waitAndVerifyListen(index: 0)
        for _ in 0..<100 where scanner.refreshing || !scanner.hasScanned {
            try await Task.sleep(for: .milliseconds(10))
        }
        scanner.selectDevice(wifiDevice.udid)
        precondition(scanCount == 1 && scanner.selectedDevice?.udid == wifiDevice.udid)

        // Initial Listen connection must NOT trigger an extra Reconnected scan while idle.
        try await Task.sleep(for: .milliseconds(750))
        precondition(scanCount == 1)

        // Simulate usbmuxd disconnect while the Wi-Fi device goes offline; reconnect sends zero Attached/Detached events.
        currentDevices.withLock { $0 = [] }
        acceptedServers.withLock { $0[0] = -1 }
        Darwin.close(firstServer)
        _ = await waitAndVerifyListen(index: 1)

        for _ in 0..<150 where scanCount < 2 || scanner.refreshing {
            try await Task.sleep(for: .milliseconds(15))
        }
        precondition(scanCount == 2)
        precondition(scanner.devices.isEmpty && scanner.selectedDevice == nil)
        precondition(scanner.disconnectedDeviceName == "Wi-Fi iPhone")

        // Focusing or remaining idle afterwards must NOT poll repeatedly.
        scanner.refreshIfNeededOnFocus()
        try await Task.sleep(for: .milliseconds(800))
        precondition(scanCount == 2)
        print("PASS  16 USBMux reconnect triggers a single coalesced rescan that clears offline Wi-Fi devices without idle polling")
    }

    @MainActor private static func accountDeletionDeepPreflightAndResume(_ root: URL) throws {
        let fm = FileManager.default
        try Core.privateDirectory(root)
        let store = Store(root: root, modelTool: URL(fileURLWithPath: "/nonexistent"))
        let targetAccount = store.add("TargetAccount", requestedAppleID: "target@example.invalid")!
        let siblingAccount = store.add("SiblingAccount", requestedAppleID: "sibling@example.invalid")!
        try store.bindIdentity(targetAccount.id, email: "target@example.invalid")
        try store.bindIdentity(siblingAccount.id, email: "sibling@example.invalid")

        for account in [targetAccount, siblingAccount] {
            let sessionDir = root.appendingPathComponent("Sessions/\(account.id.uuidString.lowercased())")
            let modelDir = root.appendingPathComponent("Models/\(account.id.uuidString)")
            let reportDir = root.appendingPathComponent("Reports/\(account.id.uuidString)")
            for dir in [sessionDir, modelDir, reportDir] { try Core.privateDirectory(dir) }
            try Data("session-\(account.id)".utf8).write(to: sessionDir.appendingPathComponent("session-v1.enc"))
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: sessionDir.appendingPathComponent("session-v1.enc").path)
            try Data("sibling-or-target-report".utf8).write(to: reportDir.appendingPathComponent("existing.json"))
        }

        let registryURL = root.appendingPathComponent("profiles.json")
        let sharedReports = root.appendingPathComponent("Reports")
        let legacyOwned = sharedReports.appendingPathComponent("owned-legacy.json")
        try Core.writeJSON(["account_profile_id": targetAccount.id.uuidString, "output": ["path": "/tmp/a.ipa"]], to: legacyOwned)

        let jobParent = root.appendingPathComponent("job-output-folder")
        try Core.privateDirectory(jobParent)
        let exitedJob = try WorkStage.create(beside: jobParent.appendingPathComponent("out.ipa"), root: root, accountID: targetAccount.id)
        var exitedRecord = try JSONSerialization.jsonObject(with: Data(contentsOf: exitedJob.registry)) as! [String: Any]
        exitedRecord["pid"] = Int32.max
        try Core.writeJSON(exitedRecord, to: exitedJob.registry)

        let archiveSubdir = root.appendingPathComponent("Reports/\(targetAccount.id.uuidString)/archive")
        try Core.privateDirectory(archiveSubdir)
        try Data("{}".utf8).write(to: archiveSubdir.appendingPathComponent("archived.json"))

        defer {
            _ = Darwin.chflags(registryURL.path, 0)
            _ = Darwin.chflags(legacyOwned.path, 0)
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: jobParent.path)
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: archiveSubdir.path)
        }

        // Static Condition 1: UF_IMMUTABLE on profiles.json must fail preflightWrite() before revocation.
        precondition(Darwin.chflags(registryURL.path, UInt32(UF_IMMUTABLE)) == 0)
        do {
            try store.preflightWrite()
            preconditionFailure("UF_IMMUTABLE profiles.json must block preflightWrite")
        } catch is DeskError {}
        precondition(Darwin.chflags(registryURL.path, 0) == 0)
        try store.preflightWrite()

        // Static Condition 2: UF_IMMUTABLE on owned legacy report must fail preflightAccountDeletion before revocation.
        precondition(Darwin.chflags(legacyOwned.path, UInt32(UF_IMMUTABLE)) == 0)
        do {
            _ = try Core.preflightAccountDeletion(targetAccount.id, root: root)
            preconditionFailure("UF_IMMUTABLE legacy report must block preflightAccountDeletion")
        } catch is DeskError {}
        precondition(Darwin.chflags(legacyOwned.path, 0) == 0)

        // Static Condition 3: 0555 job output parent directory with writable job dir must fail preflight before revocation.
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: jobParent.path)
        do {
            _ = try Core.preflightAccountDeletion(targetAccount.id, root: root)
            preconditionFailure("0555 job parent directory must block preflightAccountDeletion")
        } catch is DeskError {}
        precondition(fm.fileExists(atPath: exitedJob.directory.appendingPathComponent(".desk-job").path))
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: jobParent.path)

        // Static Condition 4: Non-empty 0555 subdirectory inside Reports/<UUID>/ must fail preflight before revocation.
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: archiveSubdir.path)
        do {
            _ = try Core.preflightAccountDeletion(targetAccount.id, root: root)
            preconditionFailure("0555 nested archive subdir must block preflightAccountDeletion")
        } catch is DeskError {}
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: archiveSubdir.path)

        // Profile and login session remain completely intact and usable after all 4 blocked preflights.
        store.selected = targetAccount.id
        precondition(store.canUseSelected)
        precondition(Core.sessionAvailability(accountID: targetAccount.id, root: root, hasLegacyKeychainSession: { _ in false }) == .saved)

        // Verify pre-revocation deletion intent can be rolled back if revocation is cancelled.
        _ = try Core.preflightAccountDeletion(targetAccount.id, root: root)
        try store.beginRevokingDeletion(targetAccount.id)
        precondition(!store.canUseSelected && store.selectedProfile?.deletionPhase == .revoking && store.selectedProfile?.deletionPending != true)
        try store.cancelRevokingDeletion(targetAccount.id)
        precondition(store.canUseSelected && store.selectedProfile?.deletionPhase == nil)

        // Dynamic post-preflight restriction 1: job parent becomes 0555 AFTER preflight succeeds -> cleanup fails without losing .desk-job;
        // Dynamic post-preflight restriction 2: genuine colliding report file is still rejected, while recorded interrupted migration resumes cleanly.
        try store.beginRevokingDeletion(targetAccount.id)
        try store.markDeleting(targetAccount.id)
        precondition(store.selectedProfile?.isPostRevocationDeleting == true)

        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: jobParent.path)
        do {
            try Core.removeAccountData(targetAccount.id, root: root)
            preconditionFailure("0555 job parent introduced after preflight should stop cleanup safely")
        } catch {}
        // Notice legacyOwned WAS already migrated before job sweep failed, AND .desk-job inside exitedJob is still preserved!
        precondition(fm.fileExists(atPath: exitedJob.directory.appendingPathComponent(".desk-job").path))

        // Also simulate an interrupted report migration (target written + recorded in pending-report-migrations.json, source temporarily locked).
        let secondLegacy = sharedReports.appendingPathComponent("second-legacy.json")
        let secondSourceMap: [String: Any] = ["account_profile_id": targetAccount.id.uuidString, "output": ["path": "/tmp/b.ipa"]]
        try Core.writeJSON(secondSourceMap, to: secondLegacy)
        let secondSourceData = try Data(contentsOf: secondLegacy)
        let secondMarkedData = try JSONSerialization.data(withJSONObject: secondSourceMap, options: [.prettyPrinted, .sortedKeys])
        let secondTarget = root.appendingPathComponent("Reports/\(targetAccount.id.uuidString)/second-legacy.json")
        try secondMarkedData.write(to: secondTarget)
        func hexSHA(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }
        let migRecord: [[String: String]] = [[
            "accountID": targetAccount.id.uuidString,
            "fileName": "second-legacy.json",
            "sourceSHA256": hexSHA(secondSourceData),
            "targetSHA256": hexSHA(secondMarkedData)
        ]]
        try JSONEncoder().encode(migRecord).write(to: root.appendingPathComponent("pending-report-migrations.json"))

        // An unrecorded colliding file with a different content must still block!
        let unrecordedLegacy = sharedReports.appendingPathComponent("unrecorded-conflict.json")
        try Core.writeJSON(["account_profile_id": targetAccount.id.uuidString, "output": ["path": "/tmp/c1.ipa"]], to: unrecordedLegacy)
        try Core.writeJSON(["account_profile_id": targetAccount.id.uuidString, "output": ["path": "/tmp/c2.ipa"]],
                           to: root.appendingPathComponent("Reports/\(targetAccount.id.uuidString)/unrecorded-conflict.json"))
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: jobParent.path)
        do {
            _ = try Core.preflightAccountDeletion(targetAccount.id, root: root)
            preconditionFailure("unrecorded report collision must still fail closed")
        } catch is DeskError {}
        try fm.removeItem(at: unrecordedLegacy)

        // Now all restrictions are lifted: retry preflight + post-revocation cleanup completes cleanly, preserving siblingAccount!
        _ = try Core.preflightAccountDeletion(targetAccount.id, root: root)
        try Core.removeAccountData(targetAccount.id, root: root)
        try store.remove(targetAccount)

        precondition(store.profiles.map(\.id) == [siblingAccount.id])
        precondition(!fm.fileExists(atPath: exitedJob.directory.path) && !fm.fileExists(atPath: exitedJob.registry.path))
        precondition(!fm.fileExists(atPath: secondLegacy.path))
        precondition(!fm.fileExists(atPath: root.appendingPathComponent("pending-report-migrations.json").path))
        precondition(!fm.fileExists(atPath: root.appendingPathComponent("Reports/\(targetAccount.id.uuidString)").path))
        precondition(fm.fileExists(atPath: root.appendingPathComponent("Reports/\(siblingAccount.id.uuidString)/existing.json").path))
        precondition(Core.sessionAvailability(accountID: siblingAccount.id, root: root, hasLegacyKeychainSession: { _ in false }) == .saved)
        print("PASS  17 Account deletion catches all 4 static restrictions before revocation and resumes interrupted cleanups safely")
    }

    @MainActor private static func batchRecoveryReportArchiveAndVerification(_ root: URL) async throws {
        let fm = FileManager.default
        let inputDir = root.appendingPathComponent("inputs")
        let outputDir = root.appendingPathComponent("outputs")
        let altDir = root.appendingPathComponent("alt-outputs")
        let storeRoot = root.appendingPathComponent("store")
        let accountID = UUID()
        let reportFolder = storeRoot.appendingPathComponent("Reports/\(accountID.uuidString)")
        for dir in [inputDir, outputDir, altDir, storeRoot, reportFolder] {
            try Core.privateDirectory(dir)
        }
        defer { _ = Darwin.chflags(reportFolder.path, 0) }

        func makeConflictStage(name: String, destFolder: URL) throws -> (input: URL, occupying: URL, item: Core.DeferredBatchSaveItem) {
            let input = inputDir.appendingPathComponent("\(name)-src.ipa")
            try Data("src-\(name)".utf8).write(to: input)
            let outURL = destFolder.appendingPathComponent("\(name).decrypted.ipa")
            let target = try Core.OutputTarget(outURL)
            let stage = try WorkStage.create(beside: outURL, root: storeRoot, accountID: accountID)
            try Data("decrypted-\(name)".utf8).write(to: stage.ipa)
            try Core.writeJSON(["oracle": ["status": "ok"], "output": ["path": stage.ipa.path]], to: stage.report)
            try Data("occupying-\(name)".utf8).write(to: outURL)
            return (input, outURL, Core.DeferredBatchSaveItem(input: input, stage: stage, failedTarget: target, lastError: "occupied"))
        }

        // 1. Recovery Path A: .retryOriginal after removing occupying file -> report MUST be archived with accountID & final output path.
        let retryCase = try makeConflictStage(name: "RetryApp", destFolder: outputDir)
        try fm.removeItem(at: retryCase.occupying)
        let retryOutcome = await Core.recoverDeferredBatchSaves(
            [retryCase.item],
            resolveTarget: { _, folder, pinned in try Core.OutputTarget(folder.appendingPathComponent("unused.ipa"), pinnedParent: pinned) },
            commitSave: { target, staged, input, forbidden, expectedSource in
                Result { try target.publishFile(staged, protecting: input, forbidding: forbidden, expectedSource: expectedSource) }
            },
            decide: { _ in .retryOriginal },
            invalid: { err in preconditionFailure("unexpected retry invalid: \(err)") }
        )
        precondition(retryOutcome.saved.count == 1 && retryOutcome.cleanupFailures.isEmpty)
        precondition(!fm.fileExists(atPath: retryCase.item.stage.directory.path))
        let retryFinalized = Core.finalizeBatchPublications(
            retryOutcome.saved.map {
                Core.BatchPublicationCandidate(input: $0.item.input, publication: $0.publication,
                                               reportData: $0.reportData, reportReadError: $0.reportReadError)
            },
            accountID: accountID,
            reportFolder: reportFolder
        )
        precondition(retryFinalized.verifiedURLs == [retryCase.occupying.standardizedFileURL])
        precondition(retryFinalized.archivedReports.count == 1 && retryFinalized.reportFailures.isEmpty)
        let retryReportJSON = try JSONSerialization.jsonObject(with: Data(contentsOf: retryFinalized.archivedReports[0])) as! [String: Any]
        precondition(retryReportJSON["account_profile_id"] as? String == accountID.uuidString)
        precondition((retryReportJSON["output"] as? [String: Any])?["path"] as? String == retryCase.occupying.path)

        // 2. Recovery Path B: .chooseDirectory(altDir) + verify retryable report data when reportFolder temporarily fails,
        // AND verify Item 3: replacing Item 1 while Item 2 is being saved excludes Item 1 from verified outputs/reports without retrying consumed stage!
        let itemOne = try makeConflictStage(name: "BatchOne", destFolder: outputDir)
        let itemTwo = try makeConflictStage(name: "BatchTwo", destFolder: outputDir)
        var commitCalls = 0
        let chooseOutcome = await Core.recoverDeferredBatchSaves(
            [itemOne.item, itemTwo.item],
            resolveTarget: { itemInput, folder, pinned in
                let stem = itemInput.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "-src", with: "")
                return try Core.OutputTarget(folder.appendingPathComponent("\(stem).decrypted.ipa"), pinnedParent: pinned)
            },
            commitSave: { target, staged, input, forbidden, expectedSource in
                commitCalls += 1
                let result = Result { try target.publishFile(staged, protecting: input, forbidding: forbidden, expectedSource: expectedSource) }
                if commitCalls == 2 {
                    // Simulate external replacement of item 1's output during item 2's save.
                    let firstSaved = altDir.appendingPathComponent("BatchOne.decrypted.ipa")
                    try! Data("external-replacement-do-not-touch".utf8).write(to: firstSaved, options: .atomic)
                }
                return result
            },
            decide: { _ in .chooseDirectory(altDir) },
            invalid: { err in preconditionFailure("unexpected chooseDirectory invalid: \(err)") }
        )
        precondition(commitCalls == 2 && chooseOutcome.saved.count == 2 && chooseOutcome.cleanupFailures.isEmpty)
        precondition(!fm.fileExists(atPath: itemOne.item.stage.directory.path) && !fm.fileExists(atPath: itemTwo.item.stage.directory.path))

        // First test report write failure preserving retryableReportData, then restore mutability and write it.
        precondition(Darwin.chflags(reportFolder.path, UInt32(UF_IMMUTABLE)) == 0)
        let blockedReportFinal = Core.finalizeBatchPublications(
            chooseOutcome.saved.map {
                Core.BatchPublicationCandidate(input: $0.item.input, publication: $0.publication,
                                               reportData: $0.reportData, reportReadError: $0.reportReadError)
            },
            accountID: accountID,
            reportFolder: reportFolder
        )
        let expectedTwoURL = altDir.appendingPathComponent("BatchTwo.decrypted.ipa").standardizedFileURL
        precondition(blockedReportFinal.verifiedURLs == [expectedTwoURL])
        precondition(blockedReportFinal.unverified.map(\.input) == [itemOne.input])
        precondition(blockedReportFinal.reportFailures.count == 1 && blockedReportFinal.reportFailures[0].retryableReportData != nil)
        precondition(try! Data(contentsOf: altDir.appendingPathComponent("BatchOne.decrypted.ipa")) == Data("external-replacement-do-not-touch".utf8))

        precondition(Darwin.chflags(reportFolder.path, 0) == 0)
        let recoveredReportURL = try Core.writePreparedReportData(blockedReportFinal.reportFailures[0].retryableReportData!, to: reportFolder)
        let twoReportJSON = try JSONSerialization.jsonObject(with: Data(contentsOf: recoveredReportURL)) as! [String: Any]
        precondition(twoReportJSON["account_profile_id"] as? String == accountID.uuidString)
        precondition((twoReportJSON["output"] as? [String: Any])?["path"] as? String == altDir.appendingPathComponent("BatchTwo.decrypted.ipa").path)
        print("PASS  18 Batch recovery archives reports across retry and alternate folder, retains retryable report data and flags post-save replacements")
    }

    private static func scopedTemporaryCleanupOnDirectoryRename(_ root: URL) throws {
        let fm = FileManager.default
        try Core.privateDirectory(root)
        let largePayload = Data(repeating: 0x5A, count: 128 * 1024)

        // 1. Cross-volume copy callback renames target folder and creates an empty folder with a later decoy file.
        let copySource = root.appendingPathComponent("cross-source.ipa")
        let copyFolder = root.appendingPathComponent("copy-dest")
        let copyRenamed = root.appendingPathComponent("copy-dest-renamed")
        try Core.privateDirectory(copyFolder)
        try largePayload.write(to: copySource)
        let copyTarget = try Core.OutputTarget(copyFolder.appendingPathComponent("Out.ipa"))
        var decoyInNewCopyFolder: URL?
        do {
            _ = try copyTarget.copyAcrossVolumes(copySource) { from, local in
                try fm.copyItem(at: from, to: local)
                try fm.moveItem(at: copyFolder, to: copyRenamed)
                try Core.privateDirectory(copyFolder)
                // Create a decoy with the exact same relative holder/file path in the new replacement folder.
                let decoyHolder = copyFolder.appendingPathComponent(local.deletingLastPathComponent().lastPathComponent)
                try Core.privateDirectory(decoyHolder)
                let decoy = decoyHolder.appendingPathComponent(local.lastPathComponent)
                try Data("later-decoy-file".utf8).write(to: decoy)
                decoyInNewCopyFolder = decoy
            }
            preconditionFailure("copyAcrossVolumes committed after folder rename")
        } catch is DeskError {}
        precondition(try! fm.contentsOfDirectory(atPath: copyRenamed.path).isEmpty)
        precondition(try! Data(contentsOf: decoyInNewCopyFolder!) == Data("later-decoy-file".utf8))
        precondition(try! Data(contentsOf: copySource) == largePayload)

        // Interrupted copy mid-stream after folder rename must also clean up partial temp files in the renamed folder.
        let interruptedFolder = root.appendingPathComponent("copy-interrupted")
        let interruptedRenamed = root.appendingPathComponent("copy-interrupted-renamed")
        try Core.privateDirectory(interruptedFolder)
        let interruptedTarget = try Core.OutputTarget(interruptedFolder.appendingPathComponent("Out.ipa"))
        do {
            _ = try interruptedTarget.copyAcrossVolumes(copySource) { from, local in
                try fm.copyItem(at: from, to: local)
                try fm.moveItem(at: interruptedFolder, to: interruptedRenamed)
                try Core.privateDirectory(interruptedFolder)
                throw DeskError("interrupted mid-copy")
            }
            preconditionFailure("interrupted copy succeeded")
        } catch is DeskError {}
        precondition(try! fm.contentsOfDirectory(atPath: interruptedRenamed.path).isEmpty)
        precondition(try! fm.contentsOfDirectory(atPath: interruptedFolder.path).isEmpty)

        // 2. Diagnostic export renames target folder in beforeCommit and places a later same-name file in the new folder.
        let diagFolder = root.appendingPathComponent("diag-dest")
        let diagRenamed = root.appendingPathComponent("diag-dest-renamed")
        try Core.privateDirectory(diagFolder)
        let diagTarget = try Core.OutputTarget(diagFolder.appendingPathComponent("UnfairPlay-diagnostic.txt"))
        var decoyDiagFile: URL?
        do {
            try Core.exportDiagnosticData(largePayload, to: diagTarget) { temp in
                try fm.moveItem(at: diagFolder, to: diagRenamed)
                try Core.privateDirectory(diagFolder)
                try Data("later-same-name-diag".utf8).write(to: temp)
                decoyDiagFile = temp
            }
            preconditionFailure("exportDiagnosticData committed after folder rename")
        } catch is DeskError {}
        precondition(try! fm.contentsOfDirectory(atPath: diagRenamed.path).isEmpty)
        precondition(!fm.fileExists(atPath: diagFolder.appendingPathComponent("UnfairPlay-diagnostic.txt").path))
        precondition(try! Data(contentsOf: decoyDiagFile!) == Data("later-same-name-diag".utf8))
        print("PASS  19 Cross-volume copy and diagnostic export remove descriptor-pinned temp files across folder renames while preserving later files")
    }

    @MainActor private static var testMuxSignals: PassthroughSubject<DeviceMonitorSignal, Never>?

    @MainActor private static func usbmuxHandshakeConfirmationAndDegradedState() async throws {
        let acceptedServers = OSAllocatedUnfairLock(initialState: [Int32]())
        defer {
            let fds = acceptedServers.withLock { state -> [Int32] in
                let copy = state
                state.removeAll()
                return copy
            }
            for fd in fds where fd >= 0 { Darwin.close(fd) }
        }

        func awaitConnection(index: Int) async -> (fd: Int32, tag: UInt32) {
            var serverFD: Int32 = -1
            for _ in 0..<200 {
                if let found = acceptedServers.withLock({ $0.count > index ? $0[index] : nil }) {
                    serverFD = found
                    break
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
            precondition(serverFD >= 0, "timed out waiting for connection \(index)")
            let fd = serverFD
            let tag = await Task.detached { () -> UInt32 in
                var one: Int32 = 1
                _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
                var hdr = Data(count: 16)
                let n = hdr.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!, 16) }
                precondition(n == 16)
                let total = hdr.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self)) }
                let reqTag = hdr.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 12, as: UInt32.self)) }
                var body = Data(count: Int(total - 16))
                let bn = body.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!, $0.count) }
                precondition(bn == body.count)
                return reqTag
            }.value
            return (fd, tag)
        }

        func sendResult(fd: Int32, tag: UInt32, number: Int) {
            let replyBody = try! PropertyListSerialization.data(
                fromPropertyList: ["MessageType": "Result", "Number": number], format: .xml, options: 0
            )
            var replyHdr = Data(count: 16)
            replyHdr.withUnsafeMutableBytes { raw in
                raw.storeBytes(of: UInt32(16 + replyBody.count).littleEndian, toByteOffset: 0, as: UInt32.self)
                raw.storeBytes(of: UInt32(1).littleEndian, toByteOffset: 4, as: UInt32.self)
                raw.storeBytes(of: UInt32(8).littleEndian, toByteOffset: 8, as: UInt32.self)
                raw.storeBytes(of: tag.littleEndian, toByteOffset: 12, as: UInt32.self)
            }
            let packet = replyHdr + replyBody
            _ = packet.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, packet.count) }
        }

        let wifiDevice = ConnectedIOSDevice(
            udid: "00008150-CAFEBABE11223344", name: "Studio iPad", productType: "iPad16,1",
            productVersion: "26.0", buildVersion: nil, connection: "Wi-Fi",
            paired: true, airfairSynced: true, airfairStatus: "synced", statusHint: nil
        )
        let currentDevices = OSAllocatedUnfairLock(initialState: [wifiDevice])
        var scanCount = 0
        let suite = "local.unfairplay.mux-handshake." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let privRoot = FileManager.default.temporaryDirectory.appendingPathComponent("ufp-mux-hs-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: privRoot) }

        let scanner = DeviceScanner(root: privRoot, defaults: defaults) {
            scanCount += 1
            return .success(currentDevices.withLock { $0 })
        }
        let signals = PassthroughSubject<DeviceMonitorSignal, Never>()
        Self.testMuxSignals = signals
        defer { Self.testMuxSignals = nil }
        let rawEvents = OSAllocatedUnfairLock(initialState: [String]())

        let stream = USBMuxEventStream(
            connectSocket: {
                var pair: [Int32] = [-1, -1]
                guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { return nil }
                let s = pair[0], c = pair[1]
                acceptedServers.withLock { $0.append(s) }
                return c
            },
            initialBackoff: 0.05,
            maxBackoff: 0.10,
            subscribeTimeout: 0.12,
            unavailableThreshold: 2
        ) { event in
            rawEvents.withLock { $0.append(event) }
            let signal: DeviceMonitorSignal = switch event {
            case "Unavailable": .degraded
            case "Recovered": .recovered
            default: .changed
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    DesktopRegression.testMuxSignals?.send(signal)
                }
            }
        }
        defer { stream.stop() }

        scanner.startMonitoringSignals(signals.eraseToAnyPublisher())

        // 1. Initial connection succeeds with matching Result(0).
        let first = await awaitConnection(index: 0)
        sendResult(fd: first.fd, tag: first.tag, number: 0)
        for _ in 0..<100 where scanner.refreshing || !scanner.hasScanned {
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(scanCount == 1 && !scanner.muxMonitoringDegraded)

        // 2. Drop first connection. On second connection, BEFORE sending Result, Reconnected must NOT have been emitted!
        currentDevices.withLock { $0 = [] }
        acceptedServers.withLock { $0[0] = -1 }
        Darwin.close(first.fd)

        let second = await awaitConnection(index: 1)
        try await Task.sleep(for: .milliseconds(50))
        precondition(rawEvents.withLock { !$0.contains("Reconnected") })

        // Reply with NON-ZERO Result(1) and deliberately keep second.fd open! Client must close & retry instead of hanging.
        sendResult(fd: second.fd, tag: second.tag, number: 1)

        // 3. Third connection arrives automatically; let it time out without sending Result -> triggers Unavailable (degraded UI indicator)!
        _ = await awaitConnection(index: 2)
        for _ in 0..<100 where !scanner.muxMonitoringDegraded {
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(scanner.muxMonitoringDegraded)
        precondition(rawEvents.withLock { !$0.contains("Reconnected") })

        // 4. Fourth connection replies with matching Result(0) -> clears degraded flag and triggers single rescan clearing offline device!
        let fourth = await awaitConnection(index: 3)
        sendResult(fd: fourth.fd, tag: fourth.tag, number: 0)
        for _ in 0..<150 where scanCount < 2 || scanner.refreshing || scanner.muxMonitoringDegraded {
            try await Task.sleep(for: .milliseconds(15))
        }
        precondition(!scanner.muxMonitoringDegraded && scanCount == 2 && scanner.devices.isEmpty)
        print("PASS  20 USBMux waits for matching Result(0), closes rejected/stalled sockets with backoff, surfaces degraded status and recovers")
    }

    @MainActor private static func multiInstanceDeviceSyncHistoryMergeAndClear(_ root: URL) throws {
        try Core.privateDirectory(root)
        let suite = "local.unfairplay.multi-scanner." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let udidA = "00008150-AAAA111122223333"
        let udidB = "00008150-BBBB444455556666"
        let udidC = "00008150-CCCC777788889999"
        func makeDevice(_ udid: String) -> ConnectedIOSDevice {
            ConnectedIOSDevice(udid: udid, name: "iPhone", productType: "iPhone17,1", productVersion: "26.0",
                               buildVersion: nil, connection: "USB", paired: true,
                               airfairSynced: false, airfairStatus: "unknown", statusHint: nil)
        }

        // Two independent scanner instances sharing the same root and UserDefaults domain.
        let scannerOne = DeviceScanner(root: root, defaults: defaults) { .success([]) }
        let scannerTwo = DeviceScanner(root: root, defaults: defaults) { .success([]) }

        scannerOne.markSynced(udidA, provider: .i4)
        scannerTwo.markSynced(udidB, provider: .i4)

        let stored = defaults.stringArray(forKey: DeviceScanner.tokenDefaultsKey(for: .i4)) ?? []
        precondition(stored.count == 2, "expected merged tokens from both instances, got \(stored.count)")
        precondition(scannerOne.airFairState(for: makeDevice(udidA), provider: .i4) == .unknown(previouslySynced: true))
        precondition(scannerOne.airFairState(for: makeDevice(udidB), provider: .i4) == .unknown(previouslySynced: true))
        precondition(scannerTwo.airFairState(for: makeDevice(udidA), provider: .i4) == .unknown(previouslySynced: true))
        precondition(scannerTwo.airFairState(for: makeDevice(udidB), provider: .i4) == .unknown(previouslySynced: true))

        // Instance one clears all history -> instance two immediately sees cleared state and subsequent write does not resurrect A or B.
        scannerOne.clearLocalSyncRecords()
        precondition(!scannerOne.hasAnyLocalSyncRecords && !scannerTwo.hasAnyLocalSyncRecords)
        precondition(scannerTwo.airFairState(for: makeDevice(udidA), provider: .i4) == .unknown(previouslySynced: false))
        precondition(scannerTwo.airFairState(for: makeDevice(udidB), provider: .i4) == .unknown(previouslySynced: false))

        scannerTwo.markSynced(udidC, provider: .i4)
        let afterClearStored = defaults.stringArray(forKey: DeviceScanner.tokenDefaultsKey(for: .i4)) ?? []
        precondition(afterClearStored.count == 1)
        precondition(scannerOne.airFairState(for: makeDevice(udidC), provider: .i4) == .unknown(previouslySynced: true))
        precondition(scannerOne.airFairState(for: makeDevice(udidA), provider: .i4) == .unknown(previouslySynced: false))
        print("PASS  21 Multiple DeviceScanner instances merge synced device records under lock and honor cross-instance clear")
    }

    @MainActor private static func revokingRelaunchAndACLDeletionPreflight(_ root: URL) throws {
        let fm = FileManager.default
        try Core.privateDirectory(root)
        let suite = "local.unfairplay.revoking-acl." + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }

        func applyACL(_ target: URL, rule: String?) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/chmod")
            if let rule {
                p.arguments = ["+a", "user:\(NSUserName()) \(rule)", target.path]
            } else {
                p.arguments = ["-N", target.path]
            }
            try p.run()
            p.waitUntilExit()
            precondition(p.terminationStatus == 0, "chmod ACL failed on \(target.path)")
        }

        // 1. Interrupted .revoking state must never auto-promote to .cleaning / isPostRevocationDeleting on relaunch.
        for mode in ["legacy-only", "invalid-file", "unreadable-directory", "normal"] {
            let dir = root.appendingPathComponent("relaunch-\(mode)")
            try Core.privateDirectory(dir)
            let id = UUID()
            let initial = Profile(id: id, name: "Relaunch", appleID: "user@example.invalid", deletionPhase: .revoking)
            try JSONEncoder().encode([initial]).write(to: dir.appendingPathComponent("profiles.json"))
            let session = dir.appendingPathComponent("Sessions/\(id.uuidString.lowercased())")
            try Core.privateDirectory(session)
            if mode == "normal" || mode == "unreadable-directory" {
                try Data("ciphertext".utf8).write(to: session.appendingPathComponent("session-v1.enc"))
            } else if mode == "invalid-file" {
                try Data().write(to: session.appendingPathComponent("session-v1.enc"))
            }
            if mode == "unreadable-directory" {
                _ = Darwin.chmod(session.path, 0)
            }
            defer { _ = Darwin.chmod(session.path, 0o700) }

            let store = Store(root: dir, modelTool: URL(fileURLWithPath: "/nonexistent"), downloadDefaults: prefs)
            _ = Darwin.chmod(session.path, 0o700)
            precondition(store.storageReady)
            precondition(!store.canUseSelected)
            let persisted = try JSONDecoder().decode([Profile].self, from: Data(contentsOf: dir.appendingPathComponent("profiles.json")))[0]
            precondition(!persisted.isPostRevocationDeleting, "mode \(mode) falsely marked post-revocation")
            precondition(persisted.isDeletingInProgress && persisted.deletionPhase == .revoking)
        }

        // 2. Extended ACL deny delete / deny delete_child must fail closed during preflight before revoking credentials.
        for mode in ["profile", "archive-file", "legacy-report", "archive-dir-child"] {
            let dir = root.appendingPathComponent("acl-\(mode)")
            try Core.privateDirectory(dir)
            let store = Store(root: dir, modelTool: URL(fileURLWithPath: "/nonexistent"), downloadDefaults: prefs)
            let id = store.add("ACLTarget", requestedAppleID: "acl@example.invalid")!.id
            let targetURL: URL
            let aclRule: String
            switch mode {
            case "profile":
                targetURL = dir.appendingPathComponent("profiles.json")
                aclRule = "deny delete"
            case "archive-file":
                let archiveDir = dir.appendingPathComponent("Reports/\(id.uuidString)/archive")
                try Core.privateDirectory(archiveDir)
                targetURL = archiveDir.appendingPathComponent("sample.json")
                try Core.writeJSON(["account_profile_id": id.uuidString, "output": ["path": "a.ipa"]], to: targetURL)
                aclRule = "deny delete"
            case "legacy-report":
                let sharedDir = dir.appendingPathComponent("Reports")
                try Core.privateDirectory(sharedDir)
                targetURL = sharedDir.appendingPathComponent("sample.json")
                try Core.writeJSON(["account_profile_id": id.uuidString, "output": ["path": "a.ipa"]], to: targetURL)
                aclRule = "deny delete"
            default:
                let repDir = dir.appendingPathComponent("Reports/\(id.uuidString)")
                try Core.privateDirectory(repDir)
                try Core.writeJSON(["account_profile_id": id.uuidString, "output": ["path": "a.ipa"]],
                                   to: repDir.appendingPathComponent("child.json"))
                targetURL = repDir
                aclRule = "deny delete_child"
            }
            try applyACL(targetURL, rule: aclRule)
            defer { if fm.fileExists(atPath: targetURL.path) { try? applyACL(targetURL, rule: nil) } }

            var blockedInPreflight = false
            do {
                try store.preflightWrite()
                _ = try Core.preflightAccountDeletion(id, root: dir)
            } catch {
                blockedInPreflight = true
            }
            precondition(blockedInPreflight, "ACL mode \(mode) bypassed preflight")
            precondition(store.selectedProfile?.isDeletingInProgress != true)
            try applyACL(targetURL, rule: nil)
            try store.preflightWrite()
            _ = try Core.preflightAccountDeletion(id, root: dir)
        }
        print("PASS  22 Interrupted revoking state stays unconfirmed across relaunch and ACL delete restrictions fail closed in preflight")
    }

    @MainActor private static func offlineBatchStagePreservationAndMissingOrReplacedDetection(_ root: URL) async throws {
        let fm = FileManager.default
        try Core.privateDirectory(root)

        // 1. Temporarily offline staging parent remounts WITHOUT user abandoning: WorkStage.recover must preserve stage.ipa and retry saves it!
        let remountRoot = root.appendingPathComponent("remount")
        let out = remountRoot.appendingPathComponent("output")
        let held = remountRoot.appendingPathComponent("held-offline")
        let alt = remountRoot.appendingPathComponent("alternate")
        try Core.privateDirectory(out)
        try Core.privateDirectory(alt)
        let input = remountRoot.appendingPathComponent("source.ipa")
        try Data("raw-input".utf8).write(to: input)
        let target = try Core.OutputTarget(out.appendingPathComponent("app.ipa"))
        let accountID = UUID()
        let stage = try WorkStage.create(beside: target.url, root: remountRoot, accountID: accountID)
        let expectedPayload = Data("verified-decrypted-payload".utf8)
        try expectedPayload.write(to: stage.ipa)
        try Core.writeJSON(["output": ["path": stage.ipa.path]], to: stage.report)
        try Data("existing-occupant".utf8).write(to: target.url)

        let deferred = Core.DeferredBatchSaveItem(input: input, stage: stage, failedTarget: target, lastError: "conflict")
        var step = 0
        var invalidNotices = 0
        let recovered = await Core.recoverDeferredBatchSaves(
            [deferred],
            resolveTarget: { _, folder, stamp in
                try Core.OutputTarget(folder.appendingPathComponent("recovered.ipa"), pinnedParent: stamp)
            },
            commitSave: { dst, src, protected, forbidden, expectedSource in
                Result { try dst.publishFile(src, protecting: protected, forbidding: forbidden, expectedSource: expectedSource) }
            },
            decide: { _ in
                step += 1
                if step == 1 {
                    try! fm.moveItem(at: out, to: held)
                    return .chooseDirectory(alt)
                }
                // Simulate drive remounting and automatic WorkStage.recover firing before the user's second save attempt!
                try! fm.moveItem(at: held, to: out)
                try! WorkStage.recover(root: remountRoot)
                precondition(fm.fileExists(atPath: stage.ipa.path), "WorkStage.recover deleted awaiting-save result on remount")
                return .chooseDirectory(alt)
            },
            invalid: { _ in invalidNotices += 1 }
        )
        precondition(step == 2 && invalidNotices == 1)
        precondition(recovered.saved.count == 1 && recovered.abandoned.isEmpty && recovered.failed.isEmpty && recovered.cleanupFailures.isEmpty)
        let publishedURL = alt.appendingPathComponent("recovered.ipa")
        let publishedBytes = try Data(contentsOf: publishedURL)
        precondition(publishedBytes == expectedPayload)
        precondition(recovered.saved[0].publication.verifiedStamp() != nil)
        precondition(!fm.fileExists(atPath: stage.directory.path))

        // 2. Exited PID crash recovery: awaiting_save record survives startup WorkStage.recover and exports via WorkStage.exportAwaitingSave.
        let crashRoot = root.appendingPathComponent("crash-awaiting")
        let crashOut = crashRoot.appendingPathComponent("out")
        let crashExportDir = crashRoot.appendingPathComponent("exported")
        try Core.privateDirectory(crashOut)
        try Core.privateDirectory(crashExportDir)
        let crashStage = try WorkStage.create(beside: crashOut.appendingPathComponent("x.ipa"), root: crashRoot, accountID: accountID)
        try expectedPayload.write(to: crashStage.ipa)
        let crashStamp = try Core.fileStamp(crashStage.ipa)
        try crashStage.markAwaitingSave(inputName: "CrashRecovered.ipa", sourceStamp: crashStamp)
        // Rewrite pid to an unused dead PID (Int32.max - 1) to simulate a new app session after crash/restart.
        var regJSON = try JSONSerialization.jsonObject(with: Data(contentsOf: crashStage.registry)) as! [String: Any]
        regJSON["pid"] = Int(Int32.max - 1)
        try Core.writeJSON(regJSON, to: crashStage.registry)
        try WorkStage.recover(root: crashRoot)
        precondition(fm.fileExists(atPath: crashStage.ipa.path), "startup WorkStage.recover deleted awaiting-save output from prior session")
        let awaiting = try WorkStage.awaitingSaveRecords(for: accountID, root: crashRoot)
        precondition(awaiting.count == 1 && awaiting[0].inputName == "CrashRecovered.ipa")
        let exportTarget = try Core.OutputTarget(crashExportDir.appendingPathComponent("CrashRecovered.ipa"))
        let exportedPub = try WorkStage.exportAwaitingSave(awaiting[0], to: exportTarget, root: crashRoot)
        let exportedBytes = try Data(contentsOf: exportTarget.url)
        precondition(exportedPub.verifiedStamp() != nil && exportedBytes == expectedPayload)
        precondition(!fm.fileExists(atPath: crashStage.directory.path) && !fm.fileExists(atPath: crashStage.registry.path))

        // 3. Permanently missing or tampered/replaced staged IPA must fail closed and record in outcome.failed.
        for tamperMode in ["missing", "replaced"] {
            let sub = root.appendingPathComponent("tamper-\(tamperMode)")
            let subOut = sub.appendingPathComponent("out")
            let subAlt = sub.appendingPathComponent("alt")
            try Core.privateDirectory(subOut)
            try Core.privateDirectory(subAlt)
            let subIn = sub.appendingPathComponent("in.ipa")
            try Data("in".utf8).write(to: subIn)
            let subTarget = try Core.OutputTarget(subOut.appendingPathComponent("a.ipa"))
            let subStage = try WorkStage.create(beside: subTarget.url, root: sub, accountID: accountID)
            try Data("authentic".utf8).write(to: subStage.ipa)
            try Data("occupy".utf8).write(to: subTarget.url)
            let subItem = Core.DeferredBatchSaveItem(input: subIn, stage: subStage, failedTarget: subTarget, lastError: "occupied")
            var subInvalid = 0
            let subResult = await Core.recoverDeferredBatchSaves(
                [subItem],
                resolveTarget: { _, folder, stamp in
                    try Core.OutputTarget(folder.appendingPathComponent("out.ipa"), pinnedParent: stamp)
                },
                commitSave: { dst, src, protected, forbidden, expectedSource in
                    Result { try dst.publishFile(src, protecting: protected, forbidding: forbidden, expectedSource: expectedSource) }
                },
                decide: { _ in
                    if tamperMode == "missing" {
                        try! fm.removeItem(at: subStage.ipa)
                    } else {
                        try! Data("forged-replacement".utf8).write(to: subStage.ipa, options: .atomic)
                    }
                    return .chooseDirectory(subAlt)
                },
                invalid: { _ in subInvalid += 1 }
            )
            precondition(subInvalid == 1 && subResult.saved.isEmpty && subResult.failed.count == 1)
            precondition(!fm.fileExists(atPath: subAlt.appendingPathComponent("out.ipa").path))
        }
        print("PASS  23 Temporarily offline batch stages survive remount and relaunch recovery while missing or replaced stages fail closed")
    }

    @MainActor private static func pendingReportPersistenceCrossVolumeOwnershipAndSourceVerification(_ root: URL) async throws {
        let fm = FileManager.default
        try Core.privateDirectory(root)

        // 1. Diagnostic export rejects replaced temp file before commit.
        let diagDir = root.appendingPathComponent("diag")
        try Core.privateDirectory(diagDir)
        let diagTarget = try Core.OutputTarget(diagDir.appendingPathComponent("diag.txt"))
        do {
            try Core.exportDiagnosticData(Data("authentic-diag".utf8), to: diagTarget) { file in
                try Data("forged-diag".utf8).write(to: file, options: .atomic)
            }
            preconditionFailure("replaced diagnostic temp file should have been rejected")
        } catch is DeskError {}
        precondition(!fm.fileExists(atPath: diagTarget.url.path))

        // 2. Cross-volume copy preserves a new file created at a renamed-and-recreated source path, and preserves unowned external replacement on error.
        let crossDir = root.appendingPathComponent("cross")
        let remoteDir = root.appendingPathComponent("remote")
        let movedStageDir = root.appendingPathComponent("moved-old-stage")
        try Core.privateDirectory(crossDir)
        try Core.privateDirectory(remoteDir)
        let stage = try WorkStage.create(beside: crossDir.appendingPathComponent("a.ipa"), root: crossDir)
        let originalBytes = Data("original-ipa-bytes".utf8)
        let laterBytes = Data("later-stage-ipa".utf8)
        try originalBytes.write(to: stage.ipa)
        let remoteTarget = try Core.OutputTarget(remoteDir.appendingPathComponent("saved.ipa"))
        let pub = try remoteTarget.copyAcrossVolumes(stage.ipa, forbidding: [stage.directory]) { from, to in
            try fm.copyItem(at: from, to: to)
            try fm.moveItem(at: stage.directory, to: movedStageDir)
            try Core.privateDirectory(stage.directory)
            try laterBytes.write(to: from)
        }
        let remoteSavedBytes = try Data(contentsOf: remoteTarget.url)
        let recreatedSourceBytes = try Data(contentsOf: stage.ipa)
        precondition(pub.verifiedStamp() != nil && remoteSavedBytes == originalBytes)
        precondition(fm.fileExists(atPath: stage.ipa.path) && recreatedSourceBytes == laterBytes)
        precondition(!fm.fileExists(atPath: movedStageDir.appendingPathComponent("result.ipa").path))

        let errSource = crossDir.appendingPathComponent("err-source.ipa")
        try originalBytes.write(to: errSource)
        let errTarget = try Core.OutputTarget(remoteDir.appendingPathComponent("err.ipa"))
        var externalReplacement: URL?
        do {
            _ = try errTarget.copyAcrossVolumes(errSource) { from, to in
                try fm.copyItem(at: from, to: to)
                try laterBytes.write(to: to, options: .atomic)
                externalReplacement = to
                throw DeskError("interrupted after external replacement")
            }
            preconditionFailure("expected copyAcrossVolumes to throw")
        } catch is DeskError {}
        precondition(externalReplacement.map { fm.fileExists(atPath: $0.path) } == true)
        let preservedReplacementBytes = try Data(contentsOf: externalReplacement!)
        precondition(preservedReplacementBytes == laterBytes)

        // 3. Durable pending report persistence when reportFolder is locked, surviving stage cleanup and recovering on retry or Store relaunch.
        let storeRoot = root.appendingPathComponent("report-store")
        try Core.privateDirectory(storeRoot)
        let suite = "local.unfairplay.pending-reports." + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        var store: Store? = Store(root: storeRoot, modelTool: URL(fileURLWithPath: "/nonexistent"), downloadDefaults: prefs)
        let accountID = store!.add("ReportOwner", requestedAppleID: "rep@example.invalid")!.id
        let reportFolder = storeRoot.appendingPathComponent("Reports/\(accountID.uuidString)")
        try Core.privateDirectory(reportFolder)
        defer { _ = Darwin.chflags(reportFolder.path, 0) }

        let savedOutDir = root.appendingPathComponent("report-out")
        try Core.privateDirectory(savedOutDir)
        let repInput = savedOutDir.appendingPathComponent("in.ipa")
        try originalBytes.write(to: repInput)
        let repStage = try WorkStage.create(beside: savedOutDir.appendingPathComponent("out.ipa"), root: storeRoot, accountID: accountID)
        try originalBytes.write(to: repStage.ipa)
        let payloadSHA = SHA256.hash(data: originalBytes).map { String(format: "%02x", $0) }.joined()
        let rawReport = try JSONSerialization.data(withJSONObject: [
            "input": ["path": repInput.path, "sha256": payloadSHA],
            "output": ["path": repStage.ipa.path, "sha256": payloadSHA],
            "complete": true
        ])
        let repTarget = try Core.OutputTarget(savedOutDir.appendingPathComponent("final.decrypted.ipa"))
        let repPub = try repTarget.publishFile(repStage.ipa, protecting: repInput, forbidding: [repStage.directory])
        repStage.markReadyForCleanup()
        try repStage.cleanup()
        precondition(!fm.fileExists(atPath: repStage.directory.path))

        precondition(Darwin.chflags(reportFolder.path, UInt32(UF_IMMUTABLE)) == 0)
        do {
            let outcome = Core.finalizeBatchPublications(
                [Core.BatchPublicationCandidate(input: repInput, publication: repPub, reportData: rawReport, reportReadError: nil)],
                accountID: accountID,
                reportFolder: reportFolder
            )
            precondition(outcome.verifiedURLs.count == 1 && outcome.archivedReports.isEmpty && outcome.reportFailures.count == 1)
        }
        store!.refreshPendingReportsCount()
        precondition(store!.pendingReportsCount(for: accountID) == 1)
        store = nil // Release lock & simulate app exit after dismissing alert.
        try await Task.sleep(for: .milliseconds(25))

        precondition(Darwin.chflags(reportFolder.path, 0) == 0)
        let relaunched = Store(root: storeRoot, modelTool: URL(fileURLWithPath: "/nonexistent"), downloadDefaults: prefs)
        precondition(relaunched.storageReady)
        for _ in 0..<100 where relaunched.pendingReportsCount(for: accountID) > 0 {
            try await Task.sleep(for: .milliseconds(15))
        }
        precondition(relaunched.pendingReportsCount(for: accountID) == 0)
        let foundReport = try IPASavedReport.find(for: repTarget.url, root: storeRoot)
        precondition(foundReport.document.output.path == repTarget.url.path)
        print("PASS  24 Pending reports persist across stage cleanup and relaunch, while cross-volume and diagnostic saves enforce source/payload identity")
    }

    @MainActor private static func deviceHistoryLockFailClosedContentionAndStagingWarning(_ root: URL) async throws {
        let fm = FileManager.default
        try Core.privateDirectory(root)
        let suite = "local.unfairplay.lock-audit." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let tokenKey = DeviceScanner.tokenDefaultsKey(for: .i4)
        let legacyKey = DeviceScanner.legacySyncedDefaultsKey(for: .i4)
        let privacy = DevicePrivacyStore(root: root)

        // 1. Broken lock (directory at .device-privacy.lock): zero unlocked mutations, clear fails closed.
        try Core.privateDirectory(privacy.lockFile)
        defaults.set(["00008150-0000000000000001"], forKey: legacyKey)
        let brokenScanner = DeviceScanner(root: root, defaults: defaults) { .success([]) }
        precondition(brokenScanner.syncHistoryLockError != nil)
        precondition(defaults.object(forKey: tokenKey) == nil && defaults.stringArray(forKey: legacyKey)?.count == 1)
        brokenScanner.markSynced("00008150-0000000000000002", provider: .i4)
        precondition(defaults.object(forKey: tokenKey) == nil)
        precondition(brokenScanner.clearLocalSyncRecords() == false)
        let brokenAsyncCleared = await brokenScanner.clearLocalSyncRecordsAsync(timeout: 0.1)
        precondition(brokenAsyncCleared == false)
        precondition(defaults.stringArray(forKey: legacyKey)?.count == 1)

        // 2. Contended lock: @MainActor returns immediately without blocking, then commits queued writes once lock frees.
        try fm.removeItem(at: privacy.lockFile)
        let holderFD = Darwin.open(privacy.lockFile.path, O_CREAT | O_RDWR, 0o600)
        precondition(holderFD >= 0 && flock(holderFD, LOCK_EX) == 0)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) {
            _ = flock(holderFD, LOCK_UN)
            Darwin.close(holderFD)
        }
        let started = ProcessInfo.processInfo.systemUptime
        let contendedScanner = DeviceScanner(root: root, defaults: defaults) { .success([]) }
        contendedScanner.reloadSyncedRecords()
        contendedScanner.markSynced("00008150-0000000000000002", provider: .i4)
        let syncElapsedMS = (ProcessInfo.processInfo.systemUptime - started) * 1000
        precondition(syncElapsedMS < 80, "MainActor blocked on contended flock for \(syncElapsedMS)ms")

        for _ in 0..<60 where (defaults.stringArray(forKey: tokenKey)?.count ?? 0) < 2 {
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(defaults.stringArray(forKey: tokenKey)?.count == 2 && defaults.object(forKey: legacyKey) == nil)
        precondition(contendedScanner.syncHistoryLockError == nil)
        let contendedCleared = await contendedScanner.clearLocalSyncRecordsAsync()
        precondition(contendedCleared == true)
        precondition(!contendedScanner.hasAnyLocalSyncRecords)

        // 3. Staging journal recovery warning surfaces missing and mismatched companion .key during scan.
        let journalURL = root.appendingPathComponent("pending-device-staging.json")
        let keyURL = root.appendingPathComponent("pending-device-staging.json.key")
        let secretA = Data(repeating: 0x11, count: 32)
        let secretB = Data(repeating: 0x22, count: 32)
        let tagA = DevicePrivacyStore.stagingKeyIDPrefix + HMAC<SHA256>.authenticationCode(
            for: Data("device-staging-key-id-v1".utf8), using: SymmetricKey(data: secretA)
        ).map { String(format: "%02x", $0) }.joined()
        let fakeToken = DevicePrivacyStore.tokenPrefix + String(repeating: "a", count: 64)
        try Core.writeJSON([
            DevicePrivacyStore.stagingMetaKeyIDField: [tagA],
            fakeToken: ["/PublicStaging/unfairplay-a.ipa"]
        ], to: journalURL)

        let warnScanner = DeviceScanner(root: root, defaults: defaults) { .success([]) }
        precondition(warnScanner.stagingRecoveryWarning != nil) // Missing .key
        try secretB.write(to: keyURL)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
        warnScanner.refresh()
        for _ in 0..<50 where warnScanner.refreshing || !warnScanner.hasScanned {
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(warnScanner.stagingRecoveryWarning != nil) // Mismatched .key

        try secretA.write(to: keyURL)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
        warnScanner.refresh()
        try await Task.sleep(for: .milliseconds(40))
        for _ in 0..<50 where warnScanner.refreshing {
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(warnScanner.stagingRecoveryWarning == nil) // Matched .key clears warning
        print("PASS  25 Device history lock fails closed without unlocked writes, avoids blocking MainActor and surfaces staging key warnings")
    }

    @MainActor private static func usbmuxDegradedStickyAcrossUSBChangeAndStrictHandshakeBudget() async throws {
        // 1. Ordinary USB .changed signal must not clear muxMonitoringDegraded before .recovered arrives.
        let suite = "local.unfairplay.mux-sticky." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ufp-sticky-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        var scans = 0
        let scanner = DeviceScanner(root: root, defaults: defaults) {
            scans += 1
            return .success([])
        }
        let subject = PassthroughSubject<DeviceMonitorSignal, Never>()
        scanner.startMonitoringSignals(subject.eraseToAnyPublisher())
        for _ in 0..<50 where scanner.refreshing || !scanner.hasScanned {
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(scans == 1 && !scanner.muxMonitoringDegraded)

        subject.send(.degraded)
        try await Task.sleep(for: .milliseconds(40))
        precondition(scanner.muxMonitoringDegraded)

        subject.send(.changed)
        try await Task.sleep(for: .milliseconds(800))
        precondition(scanner.muxMonitoringDegraded && scans == 2)

        scanner.refreshIfNeededOnFocus()
        for _ in 0..<50 where scanner.refreshing || scans < 3 {
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(scanner.muxMonitoringDegraded && scans == 3)

        subject.send(.recovered)
        try await Task.sleep(for: .milliseconds(40))
        precondition(!scanner.muxMonitoringDegraded)

        // 2. Handshake rejects fractional numbers, booleans, and chunked responses exceeding total deadline budget.
        func runMockHandshake(number: Any, chunkDelay: TimeInterval = 0, timeout: TimeInterval = 0.15) throws -> (accepted: Bool, elapsed: TimeInterval) {
            var pair: [Int32] = [-1, -1]
            precondition(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
            let server = pair[0], client = pair[1]
            let body = try PropertyListSerialization.data(
                fromPropertyList: ["MessageType": "Result", "Number": number], format: .xml, options: 0
            )
            var hdr = Data(count: 16)
            hdr.withUnsafeMutableBytes { raw in
                raw.storeBytes(of: UInt32(16 + body.count).littleEndian, toByteOffset: 0, as: UInt32.self)
                raw.storeBytes(of: UInt32(1).littleEndian, toByteOffset: 4, as: UInt32.self)
                raw.storeBytes(of: UInt32(8).littleEndian, toByteOffset: 8, as: UInt32.self)
                raw.storeBytes(of: UInt32(1).littleEndian, toByteOffset: 12, as: UInt32.self)
            }
            let full = hdr + body
            let group = DispatchGroup()
            DispatchQueue.global().async(group: group) {
                defer { Darwin.close(server) }
                var one: Int32 = 1
                _ = Darwin.setsockopt(server, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
                var req = [UInt8](repeating: 0, count: 4096)
                guard Darwin.read(server, &req, req.count) > 0 else { return }
                if chunkDelay > 0 {
                    for piece in [full.prefix(8), full[8..<16], full[16..<48], full[48...]] {
                        usleep(useconds_t(chunkDelay * 1_000_000))
                        _ = piece.withUnsafeBytes { Darwin.write(server, $0.baseAddress!, piece.count) }
                    }
                } else {
                    _ = full.withUnsafeBytes { Darwin.write(server, $0.baseAddress!, full.count) }
                }
            }
            let t0 = ProcessInfo.processInfo.systemUptime
            let ok = USBMuxEventStream.performListenHandshake(fd: client, expectedTag: 1, timeout: timeout)
            let dt = ProcessInfo.processInfo.systemUptime - t0
            Darwin.close(client)
            group.wait()
            return (ok, dt)
        }

        let hsZero = try runMockHandshake(number: 0)
        let hsOne = try runMockHandshake(number: 1)
        let hsHalf = try runMockHandshake(number: 0.5)
        let hsBool = try runMockHandshake(number: false)
        precondition(hsZero.accepted == true)
        precondition(hsOne.accepted == false)
        precondition(hsHalf.accepted == false)
        precondition(hsBool.accepted == false)
        let slowChunked = try runMockHandshake(number: 0, chunkDelay: 0.085, timeout: 0.15)
        precondition(!slowChunked.accepted && slowChunked.elapsed < 0.28,
                     "chunked handshake exceeded deadline budget: accepted=\(slowChunked.accepted) elapsed=\(slowChunked.elapsed)")
        print("PASS  26 USBMux degraded warning persists across USB-only signals and Listen handshake enforces integer zero and total deadline")
    }

    @MainActor private static func remountDeviceChangeAndPreSaveCompletionDurability(_ root: URL) async throws {
        let fm = FileManager.default
        try Core.privateDirectory(root)
        let accountID = UUID()
        let payload = Data("remount-authentic-ipa".utf8)
        let inputBytes = Data("original-encrypted-ipa".utf8)

        func shiftedDeviceStamp(_ stamp: Core.FileStamp) -> Core.FileStamp {
            Core.FileStamp(
                device: stamp.device &+ 777,
                inode: stamp.inode,
                size: stamp.size,
                mode: stamp.mode,
                modifiedSeconds: stamp.modifiedSeconds,
                modifiedNanos: stamp.modifiedNanos,
                changedSeconds: stamp.changedSeconds,
                changedNanos: stamp.changedNanos,
                generation: stamp.generation
            )
        }

        // 1A. Remounted volume (different st_dev, confirmed volume UUID + parent/stage inodes + .desk-job + file identity):
        // manual restart export succeeds and archives report.
        let manualDir = root.appendingPathComponent("remount-manual")
        try Core.privateDirectory(manualDir)
        let manualInput = manualDir.appendingPathComponent("in.ipa")
        try inputBytes.write(to: manualInput)
        let manualStage = try WorkStage.create(beside: manualDir.appendingPathComponent("first.ipa"), root: manualDir, accountID: accountID)
        try payload.write(to: manualStage.ipa)
        _ = Darwin.chmod(manualStage.ipa.path, 0o600)
        try Core.writeJSON(["output": ["path": manualStage.ipa.path]], to: manualStage.report)
        let realManualStamp = try Core.fileStamp(manualStage.ipa)!
        let oldMountManualStamp = shiftedDeviceStamp(realManualStamp)
        precondition(!oldMountManualStamp.matchesSourceFile(realManualStamp))
        try manualStage.markAwaitingSave(input: manualInput, sourceStamp: oldMountManualStamp)
        var manualJob = try JSONSerialization.jsonObject(with: Data(contentsOf: manualStage.registry)) as! [String: Any]
        manualJob["pid"] = Int(Int32.max - 2)
        try Core.writeJSON(manualJob, to: manualStage.registry)
        try WorkStage.recover(root: manualDir)
        let manualRecords = try WorkStage.review(for: accountID, root: manualDir).records
        precondition(manualRecords.count == 1)
        let manualDest = manualDir.appendingPathComponent("manual-exported.ipa")
        let manualTarget = try Core.OutputTarget(manualDest, forbidding: [manualRecords[0].directory])
        let manualPub = try WorkStage.exportAwaitingSave(manualRecords[0], to: manualTarget, root: manualDir)
        let manualExportedBytes = try Data(contentsOf: manualDest)
        precondition(manualPub.verifiedStamp() != nil && manualExportedBytes == payload)
        precondition(!fm.fileExists(atPath: manualStage.directory.path))

        // 1B. Remounted volume in active batch recovery succeeds without deleting unchanged output, while tampered file on remount is rejected.
        let activeDir = root.appendingPathComponent("remount-active")
        let activeAlt = activeDir.appendingPathComponent("alt")
        try Core.privateDirectory(activeDir)
        try Core.privateDirectory(activeAlt)
        let activeInput = activeDir.appendingPathComponent("active-in.ipa")
        try inputBytes.write(to: activeInput)
        let activeTarget = try Core.OutputTarget(activeDir.appendingPathComponent("conflict.ipa"))
        let activeStage = try WorkStage.create(beside: activeTarget.url, root: activeDir, accountID: accountID)
        try payload.write(to: activeStage.ipa)
        _ = Darwin.chmod(activeStage.ipa.path, 0o600)
        let oldMountActiveStamp = shiftedDeviceStamp(try Core.fileStamp(activeStage.ipa)!)
        try Data("occupied".utf8).write(to: activeTarget.url)
        let activeItem = Core.DeferredBatchSaveItem(
            input: activeInput, stage: activeStage, failedTarget: activeTarget,
            lastError: "conflict", sourceStamp: oldMountActiveStamp
        )
        let activeRecovered = await Core.recoverDeferredBatchSaves(
            [activeItem],
            resolveTarget: { _, folder, pin in
                try Core.OutputTarget(folder.appendingPathComponent("active-out.ipa"), pinnedParent: pin)
            },
            decide: { _ in .chooseDirectory(activeAlt) },
            invalid: { err in preconditionFailure("remounted valid file rejected: \(err)") }
        )
        let activeOutBytes = try Data(contentsOf: activeAlt.appendingPathComponent("active-out.ipa"))
        precondition(activeRecovered.saved.count == 1 && activeRecovered.failed.isEmpty && activeOutBytes == payload)

        // Genuinely modified file across st_dev change must still fail closed.
        let tamperedDir = root.appendingPathComponent("remount-tampered")
        try Core.privateDirectory(tamperedDir)
        let tamperedStage = try WorkStage.create(beside: tamperedDir.appendingPathComponent("t.ipa"), root: tamperedDir, accountID: accountID)
        try payload.write(to: tamperedStage.ipa)
        _ = Darwin.chmod(tamperedStage.ipa.path, 0o600)
        let tamperedOldStamp = shiftedDeviceStamp(try Core.fileStamp(tamperedStage.ipa)!)
        try Data("replaced-on-remount".utf8).write(to: tamperedStage.ipa, options: .atomic)
        switch tamperedStage.inspectStagedSource(expected: tamperedOldStamp, label: "t.ipa") {
        case .permanentlyInvalid:
            break
        default:
            preconditionFailure("replaced file after remount should be permanentlyInvalid")
        }

        // Unconfirmable volume (missing volume_uuid) across st_dev change must preserve stage instead of deleting it.
        let noUUIDDir = root.appendingPathComponent("remount-no-uuid")
        try Core.privateDirectory(noUUIDDir)
        let noUUIDStage = try WorkStage.create(beside: noUUIDDir.appendingPathComponent("u.ipa"), root: noUUIDDir, accountID: accountID)
        try payload.write(to: noUUIDStage.ipa)
        _ = Darwin.chmod(noUUIDStage.ipa.path, 0o600)
        let noUUIDOldStamp = shiftedDeviceStamp(try Core.fileStamp(noUUIDStage.ipa)!)
        try noUUIDStage.markAwaitingSave(input: manualInput, sourceStamp: noUUIDOldStamp)
        var noUUIDJob = try JSONSerialization.jsonObject(with: Data(contentsOf: noUUIDStage.registry)) as! [String: Any]
        noUUIDJob.removeValue(forKey: "volume_uuid")
        noUUIDJob["pid"] = Int(Int32.max - 2)
        try Core.writeJSON(noUUIDJob, to: noUUIDStage.registry)
        let noUUIDRecord = try WorkStage.review(for: accountID, root: noUUIDDir).records[0]
        do {
            _ = try WorkStage.exportAwaitingSave(
                noUUIDRecord,
                to: try Core.OutputTarget(noUUIDDir.appendingPathComponent("u-out.ipa"), forbidding: [noUUIDRecord.directory]),
                root: noUUIDDir
            )
            preconditionFailure("unconfirmable remount should pause export")
        } catch is DeskError {}
        precondition(fm.fileExists(atPath: noUUIDStage.ipa.path))

        // 2. First-save offline & locked registry before awaiting-save write must both preserve completed output across WorkStage.recover.
        for mode in ["firstSaveOffline", "registryLocked"] {
            let sub = root.appendingPathComponent(mode)
            let connected = sub.appendingPathComponent("connected")
            try Core.privateDirectory(connected)
            let subInput = sub.appendingPathComponent("src.ipa")
            try inputBytes.write(to: subInput)
            let subInputStamp = try Core.fileStamp(subInput)
            let subTarget = try Core.OutputTarget(connected.appendingPathComponent("out.ipa"))
            let subStage = try WorkStage.create(beside: subTarget.url, root: sub, accountID: accountID)
            try payload.write(to: subStage.ipa)
            _ = Darwin.chmod(subStage.ipa.path, 0o600)
            let subStamp = try Core.fileStamp(subStage.ipa)!

            if mode == "firstSaveOffline" {
                try subStage.markAwaitingSave(input: subInput, inputStamp: subInputStamp, sourceStamp: subStamp)
                let offline = sub.appendingPathComponent("offline")
                try fm.moveItem(at: connected, to: offline)
                do {
                    _ = try subTarget.publishFile(subStage.ipa, protecting: subInput, forbidding: [subStage.directory], expectedSource: subStamp)
                    preconditionFailure("offline publish unexpectedly succeeded")
                } catch {}
                try fm.moveItem(at: offline, to: connected)
            } else {
                precondition(Darwin.chflags(subStage.registry.path, UInt32(UF_IMMUTABLE)) == 0)
                defer { _ = Darwin.chflags(subStage.registry.path, 0) }
                var threwRegistryError = false
                do {
                    _ = try Core.DeferredBatchSaveItem.register(
                        input: subInput, inputStamp: subInputStamp, stage: subStage,
                        failedTarget: subTarget, lastError: "conflict", sourceStamp: subStamp
                    )
                } catch {
                    threwRegistryError = true
                }
                precondition(threwRegistryError, "locked registry must propagate registration error")
                precondition(Darwin.chflags(subStage.registry.path, 0) == 0)
            }

            var job = try JSONSerialization.jsonObject(with: Data(contentsOf: subStage.registry)) as! [String: Any]
            job["pid"] = Int(Int32.max - 2)
            try Core.writeJSON(job, to: subStage.registry)
            try WorkStage.recover(root: sub)
            precondition(fm.fileExists(atPath: subStage.ipa.path), "\(mode) stage was deleted by WorkStage.recover")
            let waiting = try WorkStage.awaitingSaveRecords(for: accountID, root: sub)
            precondition(waiting.count == 1)
            let exportedURL = sub.appendingPathComponent("recovered-\(mode).ipa")
            let exportedPub = try WorkStage.exportAwaitingSave(
                waiting[0],
                to: try Core.OutputTarget(exportedURL, forbidding: [waiting[0].directory]),
                root: sub
            )
            let exportedData = try Data(contentsOf: exportedURL)
            precondition(exportedPub.verifiedStamp() != nil && exportedData == payload)
        }
        print("PASS  27 Remounted volumes re-confirm staged files across st_dev changes and pre-save completion credentials survive offline or locked registries")
    }

    @MainActor private static func restartExportInputProtectionReportArchivingUnscopedAndCrossVolumeRecovery(_ root: URL) async throws {
        let fm = FileManager.default
        try Core.privateDirectory(root)
        let accountID = UUID()
        let originalInputBytes = Data("original-input-ipa".utf8)
        let completedBytes = Data("completed-decrypted-ipa".utf8)

        // 1. Restart export rejects overwriting original input path, hardlinks to original input, and existing files for legacy metadata-less records.
        let protectDir = root.appendingPathComponent("input-protect")
        try Core.privateDirectory(protectDir)
        let inputURL = protectDir.appendingPathComponent("Original.ipa")
        let hardlinkURL = protectDir.appendingPathComponent("HardlinkToOriginal.ipa")
        try originalInputBytes.write(to: inputURL)
        precondition(Darwin.link(inputURL.path, hardlinkURL.path) == 0)
        let pStage = try WorkStage.create(beside: protectDir.appendingPathComponent("target.ipa"), root: protectDir, accountID: accountID)
        try completedBytes.write(to: pStage.ipa)
        _ = Darwin.chmod(pStage.ipa.path, 0o600)
        try Core.writeJSON(["output": ["path": pStage.ipa.path]], to: pStage.report)
        let pStamp = try Core.fileStamp(pStage.ipa)!
        try pStage.markAwaitingSave(input: inputURL, sourceStamp: pStamp)
        var pJob = try JSONSerialization.jsonObject(with: Data(contentsOf: pStage.registry)) as! [String: Any]
        pJob["pid"] = Int(Int32.max - 2)
        try Core.writeJSON(pJob, to: pStage.registry)
        let pRecord = try WorkStage.review(for: accountID, root: protectDir).records[0]
        precondition(pRecord.suggestedExportFilename != "Original.ipa")

        for forbiddenDest in [inputURL, hardlinkURL] {
            var rejected = false
            do {
                _ = try WorkStage.exportAwaitingSave(
                    pRecord,
                    to: try Core.OutputTarget(forbiddenDest, forbidding: [pRecord.directory]),
                    root: protectDir
                )
            } catch is DeskError {
                rejected = true
            }
            precondition(rejected, "exportAwaitingSave allowed overwriting \(forbiddenDest.lastPathComponent)")
            let currentInputBytes = try Data(contentsOf: inputURL)
            precondition(currentInputBytes == originalInputBytes)
        }

        // Legacy awaiting_save record without input_path / input_stamp must refuse overwriting existing files.
        let legacyDir = root.appendingPathComponent("legacy-protect")
        try Core.privateDirectory(legacyDir)
        let existingFile = legacyDir.appendingPathComponent("Existing.ipa")
        try originalInputBytes.write(to: existingFile)
        let lStage = try WorkStage.create(beside: legacyDir.appendingPathComponent("first.ipa"), root: legacyDir, accountID: accountID)
        try completedBytes.write(to: lStage.ipa)
        _ = Darwin.chmod(lStage.ipa.path, 0o600)
        let lStamp = try Core.fileStamp(lStage.ipa)!
        var lJob = try JSONSerialization.jsonObject(with: Data(contentsOf: lStage.registry)) as! [String: Any]
        lJob["pid"] = Int(Int32.max - 2)
        lJob["awaiting_save"] = true
        lJob["input_name"] = "Existing.ipa"
        lJob["source_stamp"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(lStamp))
        try Core.writeJSON(lJob, to: lStage.registry)
        let lRecord = try WorkStage.review(for: accountID, root: legacyDir).records[0]
        var legacyOverwriteRejected = false
        do {
            _ = try WorkStage.exportAwaitingSave(
                lRecord,
                to: try Core.OutputTarget(existingFile, forbidding: [lRecord.directory]),
                root: legacyDir
            )
        } catch is DeskError {
            legacyOverwriteRejected = true
        }
        let existingAfterLegacyAttempt = try Data(contentsOf: existingFile)
        precondition(legacyOverwriteRejected && existingAfterLegacyAttempt == originalInputBytes)

        // 2. Restart export archives accompanying report.json (or falls back to PendingReports, or keeps stage.report if both fail).
        let reportFolder = protectDir.appendingPathComponent("Reports/\(accountID.uuidString)")
        let pendingFolder = Core.pendingReportsDirectory(for: accountID, root: protectDir)
        try Core.privateDirectory(reportFolder)
        try Core.privateDirectory(pendingFolder)
        defer {
            _ = Darwin.chflags(reportFolder.path, 0)
            _ = Darwin.chflags(pendingFolder.path, 0)
        }
        precondition(Darwin.chflags(reportFolder.path, UInt32(UF_IMMUTABLE)) == 0)
        precondition(Darwin.chflags(pendingFolder.path, UInt32(UF_IMMUTABLE)) == 0)
        let dualLockedDest = protectDir.appendingPathComponent("DualLockedOut.ipa")
        var dualLockedKeptStage = false
        do {
            _ = try WorkStage.exportAwaitingSave(
                pRecord,
                to: try Core.OutputTarget(dualLockedDest, forbidding: [pRecord.directory]),
                root: protectDir
            )
        } catch is DeskError {
            dualLockedKeptStage = fm.fileExists(atPath: pStage.report.path)
        }
        precondition(dualLockedKeptStage, "stage.report should be preserved when both report folders fail")
        precondition(Darwin.chflags(reportFolder.path, 0) == 0)
        precondition(Darwin.chflags(pendingFolder.path, 0) == 0)

        // Fresh export with unlocked Reports archives report and cleans stage.
        let cleanExportDest = legacyDir.appendingPathComponent("FreshNewName.ipa")
        try Core.writeJSON(["output": ["path": lStage.ipa.path]], to: lStage.report)
        let cleanPub = try WorkStage.exportAwaitingSave(
            lRecord,
            to: try Core.OutputTarget(cleanExportDest, forbidding: [lRecord.directory]),
            root: legacyDir
        )
        let legacyReportDir = legacyDir.appendingPathComponent("Reports/\(accountID.uuidString)")
        let archivedCount = (try? fm.contentsOfDirectory(atPath: legacyReportDir.path))?.filter { $0.hasSuffix(".json") }.count ?? 0
        precondition(cleanPub.verifiedStamp() != nil && archivedCount == 1 && !fm.fileExists(atPath: lStage.directory.path))

        // 3. Unscoped (accountID == nil) awaiting-save task is isolated from accounts, visible via reviewUnscoped & Store, and exportable.
        let unscopedRoot = root.appendingPathComponent("unscoped-store")
        try Core.privateDirectory(unscopedRoot)
        let suite = "local.unfairplay.unscoped." + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let uStage = try WorkStage.create(beside: unscopedRoot.appendingPathComponent("conv.a775.ipa"), root: unscopedRoot, accountID: nil)
        try completedBytes.write(to: uStage.ipa)
        _ = Darwin.chmod(uStage.ipa.path, 0o600)
        try uStage.markAwaitingSave(input: inputURL, suggestedOutputName: "Original.a775.ipa", sourceStamp: try Core.fileStamp(uStage.ipa))
        var uJob = try JSONSerialization.jsonObject(with: Data(contentsOf: uStage.registry)) as! [String: Any]
        uJob["pid"] = Int(Int32.max - 2)
        try Core.writeJSON(uJob, to: uStage.registry)
        try WorkStage.recover(root: unscopedRoot)
        let otherAccountRecords = try WorkStage.review(for: UUID(), root: unscopedRoot).records
        precondition(otherAccountRecords.isEmpty)
        let emptyAccountStore = Store(root: unscopedRoot, modelTool: URL(fileURLWithPath: "/nonexistent"), downloadDefaults: prefs)
        emptyAccountStore.refreshUnscopedJobsCount()
        precondition(emptyAccountStore.profiles.isEmpty)
        precondition(emptyAccountStore.unscopedLegacyJobsCount == 1 && emptyAccountStore.unscopedAwaitingSaveCount == 1)
        let uRecords = try WorkStage.reviewUnscoped(root: unscopedRoot).records
        precondition(uRecords.count == 1 && uRecords[0].suggestedExportFilename == "Original.a775.ipa")
        let uExported = unscopedRoot.appendingPathComponent("Original.a775.ipa")
        let uPub = try WorkStage.exportAwaitingSave(
            uRecords[0],
            to: try Core.OutputTarget(uExported, forbidding: [uRecords[0].directory]),
            root: unscopedRoot
        )
        emptyAccountStore.refreshUnscopedJobsCount()
        precondition(uPub.verifiedStamp() != nil && emptyAccountStore.unscopedLegacyJobsCount == 0 && emptyAccountStore.unscopedAwaitingSaveCount == 0)

        // 4. Cross-volume copy publication succeeds in recoverDeferredBatchSaves + archives report, while during-commit replacement publishes nothing.
        for kind in ["simulatedCrossVolume", "duringCommitReplacement"] {
            let bDir = root.appendingPathComponent("batch-\(kind)")
            let bAlt = bDir.appendingPathComponent("alt")
            try Core.privateDirectory(bDir)
            try Core.privateDirectory(bAlt)
            let bIn = bDir.appendingPathComponent("example.ipa")
            try originalInputBytes.write(to: bIn)
            let bTarget = try Core.OutputTarget(bDir.appendingPathComponent("result.ipa"))
            let bStage = try WorkStage.create(beside: bTarget.url, root: bDir, accountID: accountID)
            try completedBytes.write(to: bStage.ipa)
            _ = Darwin.chmod(bStage.ipa.path, 0o600)
            try Core.writeJSON(["output": ["path": bStage.ipa.path]], to: bStage.report)
            let bStamp = try Core.fileStamp(bStage.ipa)!
            try Data("occupying".utf8).write(to: bTarget.url)
            let bItem = Core.DeferredBatchSaveItem(input: bIn, stage: bStage, failedTarget: bTarget, lastError: "occupied", sourceStamp: bStamp)

            let bResult = await Core.recoverDeferredBatchSaves(
                [bItem],
                resolveTarget: { _, folder, pin in
                    try Core.OutputTarget(folder.appendingPathComponent("result.ipa"), pinnedParent: pin)
                },
                commitSave: { dest, src, protected, forbidden, expectedSource in
                    Result {
                        if kind == "duringCommitReplacement" {
                            try Data("forged-during-commit".utf8).write(to: src, options: .atomic)
                            return try dest.publishFile(src, protecting: protected, forbidding: forbidden, expectedSource: expectedSource)
                        } else {
                            // Force cross-volume path so destination gets a newly created inode/mtime/generation.
                            usleep(2000)
                            return try dest.copyAcrossVolumes(src, protecting: protected, forbidding: forbidden, expectedSource: expectedSource)
                        }
                    }
                },
                decide: { _ in .chooseDirectory(bAlt) },
                invalid: { _ in }
            )
            let altFile = bAlt.appendingPathComponent("result.ipa")
            if kind == "simulatedCrossVolume" {
                let finalized = Core.finalizeBatchPublications(
                    bResult.saved.map {
                        Core.BatchPublicationCandidate(input: $0.item.input, publication: $0.publication,
                                                       reportData: $0.reportData, reportReadError: $0.reportReadError)
                    },
                    accountID: accountID,
                    reportFolder: bDir.appendingPathComponent("Reports/\(accountID.uuidString)")
                )
                let savedBytes = try Data(contentsOf: altFile)
                precondition(bResult.saved.count == 1 && bResult.failed.isEmpty && finalized.archivedReports.count == 1 && savedBytes == completedBytes)
            } else {
                precondition(bResult.saved.isEmpty && bResult.failed.count == 1)
                precondition(!fm.fileExists(atPath: altFile.path), "duringCommit replacement leaked into destination")
            }
        }
        print("PASS  28 Restart export protects original inputs and archives reports, unscoped jobs are independently recoverable, and cross-volume/during-commit batch recovery is sound")
    }

    private static func pendingReportsDualLockHonestyParallelIdempotencyRelocationAndSelectiveDiscard(_ root: URL) throws {
        let fm = FileManager.default
        try Core.privateDirectory(root)

        // 1. Both Reports and PendingReports locked -> pendingReportSaved must be false while in-memory bytes remain available.
        let dualDir = root.appendingPathComponent("dual-lock")
        let dualID = UUID()
        let dualReports = dualDir.appendingPathComponent("Reports/\(dualID.uuidString)")
        let dualPending = Core.pendingReportsDirectory(for: dualID, root: dualDir)
        try Core.privateDirectory(dualReports)
        try Core.privateDirectory(dualPending)
        let dualSrc = dualDir.appendingPathComponent("src")
        let dualDst = dualDir.appendingPathComponent("saved.ipa")
        try Data("dual-ipa".utf8).write(to: dualSrc)
        let dualPub = try Core.OutputTarget(dualDst).publishFile(dualSrc)
        let rawReport = try JSONSerialization.data(withJSONObject: [
            "output": ["path": "old"],
            "description": String(repeating: "r", count: 65536)
        ])
        let candidate = Core.BatchPublicationCandidate(
            input: dualDir.appendingPathComponent("orig.ipa"),
            publication: dualPub, reportData: rawReport, reportReadError: nil
        )
        defer {
            _ = Darwin.chflags(dualReports.path, 0)
            _ = Darwin.chflags(dualPending.path, 0)
        }
        precondition(Darwin.chflags(dualReports.path, UInt32(UF_IMMUTABLE)) == 0)
        precondition(Darwin.chflags(dualPending.path, UInt32(UF_IMMUTABLE)) == 0)
        let dualOutcome = Core.finalizeBatchPublications([candidate], accountID: dualID, reportFolder: dualReports)
        precondition(Darwin.chflags(dualReports.path, 0) == 0)
        precondition(Darwin.chflags(dualPending.path, 0) == 0)
        precondition(dualOutcome.reportFailures.count == 1)
        precondition(dualOutcome.reportFailures[0].pendingReportSaved == false)
        precondition(dualOutcome.reportFailures[0].pendingSaveError != nil)
        precondition(dualOutcome.reportFailures[0].retryableReportData != nil)
        precondition(Core.pendingReports(for: dualID, root: dualDir).isEmpty)

        // 2. Parallel retryPendingReports & relocated root directory write exactly one report into active root/Reports/<id>.
        let relocSource = root.appendingPathComponent("reloc-before")
        let relocDest = root.appendingPathComponent("reloc-after")
        let relocID = UUID()
        let relocOldReports = relocSource.appendingPathComponent("Reports/\(relocID.uuidString)")
        try Core.privateDirectory(relocOldReports)
        defer { _ = Darwin.chflags(relocOldReports.path, 0) }
        precondition(Darwin.chflags(relocOldReports.path, UInt32(UF_IMMUTABLE)) == 0)
        let singleLockedOutcome = Core.finalizeBatchPublications([candidate], accountID: relocID, reportFolder: relocOldReports)
        precondition(Darwin.chflags(relocOldReports.path, 0) == 0)
        precondition(singleLockedOutcome.reportFailures.count == 1 && singleLockedOutcome.reportFailures[0].pendingReportSaved == true)
        precondition(Core.pendingReports(for: relocID, root: relocSource).count == 1)

        try fm.moveItem(at: relocSource, to: relocDest)
        let parallelErrors = OSAllocatedUnfairLock(initialState: [Error]())
        DispatchQueue.concurrentPerform(iterations: 4) { _ in
            do {
                _ = try Core.retryPendingReports(for: relocID, root: relocDest)
            } catch {
                parallelErrors.withLock { $0.append(error) }
            }
        }
        precondition(parallelErrors.withLock { $0.isEmpty })
        precondition(!fm.fileExists(atPath: relocSource.path), "relocated retry recreated old root directory")
        let activeReportsDir = relocDest.appendingPathComponent("Reports/\(relocID.uuidString)")
        let writtenFiles = try fm.contentsOfDirectory(at: activeReportsDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        precondition(writtenFiles.count == 1 && Core.pendingReports(for: relocID, root: relocDest).isEmpty)

        // 3. Selective discard removes only confirmed valid records while preserving unconfirmed new records and damaged files.
        let discDir = root.appendingPathComponent("selective-discard")
        let discID = UUID()
        let discReports = discDir.appendingPathComponent("Reports/\(discID.uuidString)")
        try Core.privateDirectory(discReports)
        defer { _ = Darwin.chflags(discReports.path, 0) }
        precondition(Darwin.chflags(discReports.path, UInt32(UF_IMMUTABLE)) == 0)
        let o1 = Core.finalizeBatchPublications([candidate], accountID: discID, reportFolder: discReports)
        let o2 = Core.finalizeBatchPublications([candidate], accountID: discID, reportFolder: discReports)
        precondition(Darwin.chflags(discReports.path, 0) == 0)
        precondition(o1.reportFailures[0].pendingReportSaved && o2.reportFailures[0].pendingReportSaved)
        let pendingDir = Core.pendingReportsDirectory(for: discID, root: discDir)
        let badFile = pendingDir.appendingPathComponent("corrupt.json")
        try Data("{incomplete".utf8).write(to: badFile)

        let reviewBefore = Core.reviewPendingReports(for: discID, root: discDir)
        precondition(reviewBefore.records.count == 2 && reviewBefore.damaged.count == 1)
        let firstConfirmedID = reviewBefore.records[0].id
        let secondUnconfirmedID = reviewBefore.records[1].id

        try Core.discardPendingReports(for: discID, matching: [firstConfirmedID], root: discDir)
        let reviewMid = Core.reviewPendingReports(for: discID, root: discDir)
        precondition(reviewMid.records.map(\.id) == [secondUnconfirmedID])
        precondition(fm.fileExists(atPath: badFile.path), "selective discard deleted damaged file")

        try Core.discardPendingReports(for: discID, root: discDir)
        let reviewEnd = Core.reviewPendingReports(for: discID, root: discDir)
        precondition(reviewEnd.records.isEmpty && reviewEnd.damaged.count == 1 && fm.fileExists(atPath: badFile.path))
        print("PASS  29 Pending reports report dual-write failures accurately, archive idempotently into active root under concurrency, and preserve damaged or unconfirmed files on discard")
    }
}
