import SwiftUI
import AppKit
import UniformTypeIdentifiers

extension ContentView {
    func acceptDroppedFiles(_ providers: [NSItemProvider]) -> Bool {
        guard !providers.isEmpty else { return false }
        let ticket = imports.begin()
        let group = DispatchGroup()
        var urls = [URL?](repeating: nil, count: providers.count)
        for (index, provider) in providers.enumerated() {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                DispatchQueue.main.async {
                    urls[index] = url
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) {
            addInputIPAs(urls.compactMap { $0 }, requested: providers.count, ticket: ticket)
        }
        return true
    }

    func addInputIPAs(_ files: [URL], requested: Int? = nil, ticket: UUID? = nil) {
        let id = ticket ?? imports.begin()
        Task { @MainActor in
            let batch = await Task.detached(priority: .userInitiated) {
                IPAImportQueue.Batch.inspect(files, requested: requested ?? files.count)
            }.value
            guard page == .decrypt else { return }
            let batches = imports.finish(id, batch)
            guard !batches.isEmpty else { return }
            let items = batches.flatMap(\.items)
            var next = selectedIPAs
            var added: [URL] = []
            for (url, stamp) in items where next.add(url, stamp: stamp) { added.append(url) }
            selectedIPAs = next
            let defaultRoot = defaultDownloadFolder.standardizedFileURL
            let knownDownloads = Set(downloadedIPAs.map { $0.url.standardizedFileURL })
            var imported = Set(manuallyAddedIPAs)
            manuallyAddedIPAs.append(contentsOf: added.filter { url in
                let canonical = url.standardizedFileURL
                let inDefaultFolder = canonical.deletingLastPathComponent().standardizedFileURL == defaultRoot
                return !inDefaultFolder && !knownDownloads.contains(canonical) && imported.insert(canonical).inserted
            })
            refreshIPAReferences()
            let invalid = batches.reduce(0) { $0 + $1.requested } - items.count
            let duplicate = items.count - added.count
            let reasons = [invalid > 0 ? "\(invalid) 份非 IPA 或不可读" : nil,
                           duplicate > 0 ? "\(duplicate) 份已选中" : nil].compactMap { $0 }
            let message = "已添加 \(added.count) 份 IPA"
            if runner.busy && !reasons.isEmpty { noticeText = ([message] + reasons).joined(separator: " · ") }
            else { showCompletion(message, detail: reasons.isEmpty ? nil : reasons.joined(separator: " · "),
                                  symbol: added.isEmpty ? "info.circle" : "checkmark.circle.fill") }
        }
    }

    func addIPAsFromPicker() {
        let picker = NSOpenPanel()
        picker.directoryURL = defaultDownloadFolder
        picker.allowedContentTypes = [UTType(filenameExtension: "ipa") ?? .data]
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = true
        if picker.runModal() == .OK { addInputIPAs(picker.urls) }
    }

    func trashSelectedIPAs() {
        guard !runner.busy else { return }
        refreshIPAReferences()
        let snapshot = selectedIPAs
        guard !snapshot.files.isEmpty else { return }
        Task { @MainActor in
            let facts = await snapshot.checkedFacts()
            guard !runner.busy, page == .decrypt, selectedIPAs == snapshot else { return }
            guard !selectedIPAs.discardChanged(facts), snapshot.expected.count == snapshot.files.count else {
                ipaFolderRevision += 1
                selectionChangedNotice()
                return
            }
            // Pin the latest verified full stamp for the confirmation, without
            // changing the user's selected identity while scans are in flight.
            let expected = Dictionary(uniqueKeysWithValues: snapshot.files.compactMap { file in
                facts[file]?.stamp.map { (file.path, $0) }
            })
            guard expected.count == snapshot.files.count else { selectionChangedNotice(); return }
            confirmSelectedTrash(snapshot, expected: expected)
        }
    }

    func trashSingleIPA(_ file: URL, displayedStamp: Core.FileStamp?) {
        guard !runner.busy else { return }
        refreshIPAReferences()
        let canonical = file.standardizedFileURL
        guard let displayedStamp else {
            ipaFolderRevision += 1
            selectionChangedNotice()
            return
        }
        Task { @MainActor in
            let verified = await Task.detached(priority: .userInitiated) {
                Core.verifiedSingleTrashStamp(for: canonical, displayed: displayedStamp)
            }.value
            guard !runner.busy else { return }
            guard let stamp = verified else {
                ipaFolderRevision += 1
                selectionChangedNotice()
                return
            }
            trashRequest = makeTrashRequest(files: [canonical], expected: [canonical.path: stamp], requiredSelection: nil)
        }
    }

    func makeTrashRequest(files: [URL], expected: [String: Core.FileStamp],
                          requiredSelection: IPASelection?, skippedCount: Int = 0,
                          fallbackNames: [URL: (name: String, version: String?)] = [:]) -> TrashRequest {
        let items = files.map { file -> TrashPreviewItem in
            let canonical = file.standardizedFileURL
            let pinnedStamp = expected[canonical.path] ?? expected[file.path]
            let cachedEntry = ipaStatuses[canonical]
            let matchingEntry = (cachedEntry?.matchesPinned(pinnedStamp) == true) ? cachedEntry : nil
            let fallback = fallbackNames[canonical]
            let title = matchingEntry?.metadata.name ?? fallback?.name ?? canonical.deletingPathExtension().lastPathComponent
            let version = matchingEntry?.metadata.version ?? fallback?.version
            let bytes = matchingEntry?.metadata.bytes ?? pinnedStamp?.size ?? 0
            let badge: String? = {
                if matchingEntry?.metadata.isC1F2Personalized == true { return "c1f2 永签" }
                if matchingEntry?.status == .clear { return "已解密" }
                if matchingEntry?.status == .encrypted { return "未解密" }
                return nil
            }()
            return TrashPreviewItem(url: canonical, title: title, version: version, badge: badge, icon: matchingEntry?.icon, bytes: bytes)
        }
        return TrashRequest(items: items, expected: expected, requiredSelection: requiredSelection, skippedCount: skippedCount)
    }

    private func confirmSelectedTrash(_ snapshot: IPASelection, expected: [String: Core.FileStamp]) {
        trashRequest = makeTrashRequest(files: snapshot.files, expected: expected, requiredSelection: snapshot)
    }

    func performConfirmedTrash(_ request: TrashRequest) {
        trashRequest = nil
        Task { @MainActor in
            guard !runner.busy else { return }
            if let snapshot = request.requiredSelection {
                guard selectedIPAs == snapshot else {
                    selectionChangedNotice()
                    return
                }
            }
            let outcome = await runner.trashFiles(request.items.map(\.url), expected: request.expected)
            switch outcome {
            case .success(let (removed, failures)):
                completeIPATrash(removed: removed, failures: failures)
            case .failure(let error):
                alertText = error.localizedDescription
            }
        }
    }

    func processSelectedIPAs(verifyOnly: Bool) {
        guard !runner.busy, store.canUseSelected, store.modelReady,
              let model = store.profileURL, let accountID = store.selected else { return }
        refreshIPAReferences()
        let snapshot = selectedIPAs
        let inputs = verifyOnly ? inputIPAs : decryptableIPAs
        guard let first = inputs.first else { return }
        let batch = inputs.count > 1

        let destinationPlan: Core.SaveDestinationPlan?
        if verifyOnly {
            destinationPlan = nil
        } else if saveProcessedIPAsDirectly {
            guard let folder = downloadDirectory() else { return }
            destinationPlan = .directory(folder)
        } else if batch {
            let picker = NSOpenPanel()
            picker.directoryURL = defaultDownloadFolder
            picker.canChooseDirectories = true
            picker.canChooseFiles = false
            picker.canCreateDirectories = true
            picker.message = "选择批量解密后的 IPA 保存文件夹。"
            picker.prompt = "选择输出文件夹"
            guard picker.runModal() == .OK, let folder = picker.url else { return }
            destinationPlan = .directory(folder)
        } else {
            let picker = NSSavePanel()
            picker.directoryURL = defaultDownloadFolder
            picker.nameFieldStringValue = first.deletingPathExtension().lastPathComponent + ".decrypted.ipa"
            picker.allowedContentTypes = [UTType(filenameExtension: "ipa") ?? .data]
            guard picker.runModal() == .OK, let file = picker.url else { return }
            do {
                destinationPlan = try Core.SaveDestinationPlan.captureSingleSave(file, protecting: first)
            } catch let error as DeskError {
                noticeText = error.localizedDescription
                return
            } catch {
                alertText = error.localizedDescription
                return
            }
        }

        let reportFolder = store.root.appendingPathComponent("Reports/\(accountID.uuidString)")
        if destinationPlan != nil {
            do { try Core.privateDirectory(reportFolder) }
            catch { alertText = error.localizedDescription; return }
        }

        Task { @MainActor in
            guard selectedIPAs == snapshot, store.selected == accountID else { return }
            guard let batchToken = runner.beginBatch(verifyOnly ? "正在验证 IPA" : "正在解密 IPA") else { return }
            completionNotice = nil
            var completed = 0
            var cancelled = false
            var abandonedSingleSave = false
            var issues: [String] = []
            var outputs: [URL] = []
            defer { ipaBatchPosition = nil; runner.finishBatch(batchToken) }

            for (index, input) in inputs.enumerated() {
                if runner.cancelled { cancelled = true; break }
                if batch { ipaBatchPosition = "\(index + 1)/\(inputs.count)" }
                runner.recordStage("正在准备 \(input.lastPathComponent)")
                do {
                    let fact = await Task.detached(priority: .userInitiated) { IPAFileFact.readable(input) }.value
                    if runner.cancelled { cancelled = true; break }
                    guard snapshot.stamps[input]?.matchesIPA(fact.stamp) == true else {
                        if selectedIPAs.stamps[input] == snapshot.stamps[input] { selectedIPAs.remove([input]) }
                        throw DeskError("所选文件已变化或不可读，请核对后重新选择。")
                    }
                    let target = try destinationPlan.map { plan -> Core.OutputTarget in
                        switch plan {
                        case .directory(let folder):
                            return try unusedDecryptedTarget(for: input, in: folder)
                        case .singleTarget(let captured):
                            return captured
                        }
                    }
                    let stage = try target.map { try WorkStage.create(beside: $0.url, root: store.root, accountID: accountID) }
                    defer {
                        if let stage {
                            do { try stage.cleanup() }
                            catch {
                                runner.recordBatchFailure("清理 \(input.lastPathComponent) 临时目录失败", detail: error.localizedDescription)
                                issues.append("\(input.lastPathComponent)：临时目录清理失败。")
                            }
                        }
                        runner.finishCompletion()
                    }

                    var arguments = [verifyOnly ? "verify" : "decrypt", "--input", input.path, "--model", model.path]
                    if let stage { arguments += ["--output", stage.ipa.path, "--report", stage.report.path] }
                    let title = verifyOnly ? "正在验证 \(input.lastPathComponent)" : "正在解密 \(input.lastPathComponent)"
                    let ok = await withCheckedContinuation { continuation in
                        runner.launch(tool("unfairplay"), arguments, title: title, holdsCompletion: true, batchID: batchToken) {
                            continuation.resume(returning: $0)
                        }
                    }
                    if runner.cancelled {
                        cancelled = true
                        break
                    }
                    guard ok else {
                        issues.append(Core.operationError(title: input.lastPathComponent, hint: runner.hint, output: runner.output))
                        continue
                    }
                    if let stage, let target {
                        let saved: URL
                        if batch {
                            let outcome = await runner.saveFile { try target.commit(stage.ipa, protecting: input) }
                            try outcome.get()
                            saved = target.url
                        } else {
                            guard let file = await saveCompletedIPA(stage.ipa, destination: target, protecting: input) else {
                                abandonedSingleSave = true
                                continue
                            }
                            saved = file
                        }
                        completed += 1
                        let file = saved.standardizedFileURL
                        outputs.append(file)
                        do {
                            try Core.finalizeReport(stage.report, output: saved, accountID: accountID)
                            let report = try JSONSerialization.jsonObject(with: Data(contentsOf: stage.report))
                            try Core.writeJSON(report, to: reportFolder.appendingPathComponent("\(UUID().uuidString).json"))
                        } catch {
                            runner.recordBatchFailure("写入 \(saved.lastPathComponent) 解密报告失败", detail: error.localizedDescription)
                            issues.append("\(saved.lastPathComponent)：已保存，报告写入失败。\(error.localizedDescription)")
                        }
                    } else {
                        completed += 1
                    }
                } catch {
                    runner.recordBatchFailure("处理 \(input.lastPathComponent) 失败", detail: error.localizedDescription)
                    issues.append("\(input.lastPathComponent)：\(error.localizedDescription)")
                }
            }

            ipaBatchPosition = nil
            runner.finishBatch(batchToken)

            var known = Set(recentIPAOutputs)
            recentIPAOutputs.append(contentsOf: outputs.filter { known.insert($0).inserted })
            if !verifyOnly { ipaFolderRevision += 1 }
            if cancelled || !issues.isEmpty {
                var summary = verifyOnly ? "已通过验证 \(completed)/\(inputs.count) 份 IPA。" : "已保存 \(completed)/\(inputs.count) 份 IPA。"
                if cancelled { summary += "\n批次已取消。" }
                if !issues.isEmpty {
                    summary += "\n\n" + issues.prefix(4).joined(separator: "\n\n")
                    if issues.count > 4 { summary += "\n\n另有 \(issues.count - 4) 条问题。" }
                }
                alertText = summary
            } else if abandonedSingleSave {
                runner.title = "已放弃保存结果"
            } else if verifyOnly {
                showCompletion(completed == 1 ? "IPA 验证通过" : "已验证 \(completed) 份 IPA")
            } else {
                showCompletion(
                    completed == 1 ? "IPA 已解密保存" : "已解密保存 \(completed) 份 IPA",
                    detail: outputs.count == 1 ? outputs.first?.lastPathComponent : nil
                )
            }
        }
    }

    private func unusedDecryptedTarget(for input: URL, in folder: URL) throws -> Core.OutputTarget {
        let name = input.deletingPathExtension().lastPathComponent
        var index = 1
        while true {
            let suffix = index == 1 ? "" : "-\(index)"
            let target = try Core.OutputTarget(folder.appendingPathComponent("\(name)\(suffix).decrypted.ipa"))
            if target.original == nil { return target }
            index += 1
        }
    }
}

struct TrashPreviewItem: Identifiable {
    let url: URL
    let title: String
    let version: String?
    let badge: String?
    let icon: NSImage?
    let bytes: Int64
    var id: String { url.path }
}

struct TrashRequest: Identifiable {
    let id = UUID()
    let items: [TrashPreviewItem]
    let expected: [String: Core.FileStamp]
    let requiredSelection: IPASelection?
    let skippedCount: Int

    var totalBytes: Int64 {
        items.reduce(0) { $0 + max(0, $1.bytes) }
    }

    var folderSummary: String {
        let folders = Set(items.map { $0.url.deletingLastPathComponent().path })
        if folders.count == 1, let single = folders.first {
            return URL(fileURLWithPath: single).lastPathComponent
        }
        return "\(folders.count) 个文件夹"
    }
}

struct TrashConfirmationSheet: View {
    let request: TrashRequest
    let confirm: () -> Void
    let cancel: () -> Void

    private var titleText: String {
        request.items.count == 1 ? "将此 IPA 移到废纸篓？" : "将选中的 \(request.items.count) 份 IPA 移到废纸篓？"
    }

    private var subtitleText: String {
        var parts: [String] = []
        if request.totalBytes > 0 {
            parts.append("共 " + ByteCountFormatter.string(fromByteCount: request.totalBytes, countStyle: .file))
        }
        parts.append("位于 " + request.folderSummary)
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(spacing: 15) {
            VStack(spacing: 8) {
                Image(systemName: "trash")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(Color.red)
                    .frame(width: 48, height: 48)
                    .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 13))
                    .accessibilityHidden(true)
                Text(titleText).font(.system(size: 17, weight: .semibold))
                Text(subtitleText).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                Text("移入系统废纸篓后仍可随时还原；账户档案、模型与已保存的解密报告不受影响。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(2)
            }
            .frame(maxWidth: .infinity)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(request.items.enumerated()), id: \.element.id) { index, item in
                        HStack(spacing: 10) {
                            Group {
                                if let icon = item.icon {
                                    Image(nsImage: icon).resizable().scaledToFit()
                                } else {
                                    Image(systemName: "doc.zipper")
                                        .font(.system(size: 17, weight: .light))
                                        .foregroundStyle(DeskAppearance.accent)
                                }
                            }
                            .frame(width: 28, height: 28)
                            .clipShape(RoundedRectangle(cornerRadius: 6.5))

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(item.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                                    if let ver = item.version, !ver.isEmpty {
                                        Text(ver).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    if let badge = item.badge {
                                        Text(badge)
                                            .font(.system(size: 9.5, weight: .medium))
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 5).padding(.vertical, 1)
                                            .background(Color.primary.opacity(0.055), in: Capsule())
                                    }
                                }
                                Text(item.url.lastPathComponent)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }

                            Spacer(minLength: 8)

                            if item.bytes > 0 {
                                Text(ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file))
                                    .font(.system(size: 10.5).monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .fixedSize()
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .help(item.url.path)

                        if index < request.items.count - 1 {
                            Divider().padding(.leading, 50)
                        }
                    }
                }
            }
            .frame(maxHeight: min(CGFloat(request.items.count) * 46 + 4, 214))
            .background(DeskAppearance.background, in: RoundedRectangle(cornerRadius: 11))
            .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(Color.primary.opacity(0.045), lineWidth: 1))

            if request.skippedCount > 0 {
                Label("已自动跳过 \(request.skippedCount) 条状态未核对的记录", systemImage: "info.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack(spacing: 10) {
                if request.items.count == 1, let single = request.items.first {
                    Button("在 Finder 中显示") {
                        NSWorkspace.shared.activateFileViewerSelecting([single.url])
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 11.5))
                }
                Spacer()
                Button("取消", role: .cancel, action: cancel)
                    .keyboardShortcut(.cancelAction)
                Button(request.items.count == 1 ? "移到废纸篓" : "移到废纸篓（\(request.items.count)）", action: confirm)
                    .buttonStyle(DeskDestructiveButtonStyle(compact: true))
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 436)
    }
}
