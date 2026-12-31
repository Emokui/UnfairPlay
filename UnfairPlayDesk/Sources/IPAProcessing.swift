import SwiftUI
import AppKit
import UniformTypeIdentifiers
import os

extension ContentView {
    func acceptDroppedFiles(_ providers: [NSItemProvider]) -> Bool {
        guard !providers.isEmpty else { return false }
        let ticket = imports.begin()
        let group = DispatchGroup()
        let count = providers.count
        let urls = OSAllocatedUnfairLock(initialState: [URL?](repeating: nil, count: count))
        for (index, provider) in providers.enumerated() {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                urls.withLock { $0[index] = url }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            let ordered = urls.withLock { $0.compactMap { $0 } }
            addInputIPAs(ordered, requested: count, ticket: ticket)
        }
        return true
    }

    func addInputIPAs(_ files: [URL], requested: Int? = nil, ticket: UUID? = nil) {
        let id = ticket ?? imports.begin()
        Task { @MainActor in
            let batch = await Task.detached(priority: .userInitiated) {
                IPAImportQueue.Batch.inspect(files, requested: requested ?? files.count)
            }.value
            let batches = imports.finish(id, batch)
            guard !batches.isEmpty else { return }
            var next = selectedIPAs
            var added = Set<URL>()
            var verified: [(URL, Core.FileStamp)] = []
            for batch in batches {
                for (url, stamp) in batch.items {
                    let selected = !batch.selectOnFinish || next.selectImport(url, stamp: stamp)
                    if selected { added.insert(url) }
                    verified.append((url, stamp))
                }
            }
            if next != selectedIPAs { selectedIPAs = next }
            rememberImports(verified, hidden: Set(batches.flatMap(\.hidden)))
            refreshIPAReferences()
            let deselected = batches.reduce(0) { $0 + $1.deselected }
            let count = batches.reduce(0) { $0 + $1.items.count }
            let invalid = batches.reduce(0) { $0 + $1.requested } - count - deselected
            let duplicate = count - added.count
            let reasons = [invalid > 0 ? "\(invalid) 份非 IPA 或不可读" : nil,
                           duplicate > 0 ? "\(duplicate) 份已选中" : nil,
                           deselected > 0 ? "\(deselected) 份已取消勾选" : nil].compactMap { $0 }
            let message = "已添加 \(added.count) 份 IPA"
            if runner.busy && !reasons.isEmpty { noticeText = ([message] + reasons).joined(separator: " · ") }
            else { showCompletion(message, detail: reasons.isEmpty ? nil : reasons.joined(separator: " · "),
                                  symbol: added.isEmpty ? "info.circle" : "checkmark.circle.fill") }
        }
    }

    func rememberImports(_ items: [(URL, Core.FileStamp)], hidden: Set<URL> = []) {
        guard !items.isEmpty else { return }
        let folder = defaultDownloadFolder.standardizedFileURL
        let history = Dictionary(downloadedIPAs.map { ($0.url.standardizedFileURL, $0) },
                                 uniquingKeysWith: { first, _ in first })
        var existing = Set(manuallyAddedIPAs)
        var records = manuallyAddedIPAs
        for (url, stamp) in items {
            let file = url.standardizedFileURL
            if let cached = ipaStatuses[file], !cached.matchesPinned(stamp) { ipaStatuses[file] = nil }
            // Even a duplicate or a library-only drop can be a deliberate
            // re-import of the original file after Finder put it back.
            movingIPAStamps[file.path]?.reimported = stamp
            guard file.deletingLastPathComponent().standardizedFileURL != folder || hidden.contains(file),
                  history[file]?.matchesDownload(stamp) != true, existing.insert(file).inserted else { continue }
            records.append(file)
        }
        if records != manuallyAddedIPAs { manuallyAddedIPAs = records }
        // Re-read same-path replacements even when the set of URLs did not change.
        ipaFolderRevision &+= 1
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
        requestIPATrash(.decrypt(selectedIPAs))
    }

    private func isCurrentTrashSelection(_ source: TrashSelection) -> Bool {
        switch source {
        case .decrypt(let snapshot): page == .decrypt && selectedIPAs == snapshot && !hasHiddenSelection && !imports.pending
        case .device(let snapshot): page == .device && visibleDeviceBatch(snapshot)
        }
    }

    // Visibility and identity are separate. A rescan can remove or replace
    // a file while every remaining row is still visible.
    @discardableResult
    func invalidateChangedTrash() -> Bool {
        let source: TrashSelection
        if let shown = trashRequest?.requiredSelection {
            source = shown
        } else if case .batchTrash(let pending) = fileActions.pending {
            source = pending
        } else { return false }
        switch source {
        case .decrypt(let original): guard page == .decrypt, selectedIPAs != original else { return false }
        case .device(let original): guard page == .device, deviceLibrary.batch != original else { return false }
        }
        fileActions.cancel(.batchTrash(source))
        if let current = trashRequest, current.requiredSelection == source {
            reportTrashChange(current)
            trashRequest = nil
        } else { noticeText = Self.fileChangedMessage }
        return true
    }

    private func currentTrashSource(_ request: TrashRequest) -> Bool {
        guard store.canWriteRecords, !runner.busy, page == request.page else { return false }
        if let selection = request.requiredSelection { return isCurrentTrashSelection(selection) }
        if !request.downloads.isEmpty {
            let history = Set(downloadedIPAs.map(\.identity))
            return store.canEditDownloads && request.downloads.isSubset(of: history)
        }
        guard let file = request.items.first?.url, request.items.count == 1 else { return false }
        switch page {
        case .decrypt: return visibleDecryptFiles?.contains(file) != false
        case .device: return deviceLibrary.batch == nil && visibleDeviceRows([file]).rows.first?.id == file
        default: return false
        }
    }

    // Single rows and download history have no batch selection. The exact
    // preview, not the currently selected subset, is authoritative for all.
    @discardableResult
    func validateTrash(_ request: TrashRequest, facts: [URL: IPAFileFact]) -> Bool {
        guard trashRequest?.id == request.id else { return false }
        let changed = request.items.filter { item in
            guard let expected = request.expected[item.url.path] else { return true }
            guard let fact = facts[item.url] else { return true }
            return request.items.count == 1 ? fact.stamp != expected : !expected.matchesIPA(fact.stamp)
        }
        guard !changed.isEmpty || request.items.isEmpty || !currentTrashSource(request) else { return true }
        reportTrashChange(request)
        trashRequest = nil
        // Do not discard a new selection or infer a replacement from a partial scan.
        let stale = Set(changed.map(\.url))
        func stalePin(_ url: URL, _ pin: Core.FileStamp?) -> Bool {
            stale.contains(url) && pin?.matchesIPA(request.expected[url.path]) == true &&
                pin?.matchesIPA(facts[url]?.stamp) != true
        }
        let old = Set(selectedIPAs.files.filter { stalePin($0, selectedIPAs.stamps[$0]) })
        if !old.isEmpty { selectedIPAs.remove(old) }
        if let selected = deviceSelection, stalePin(selected.url, selected.stamp) { deviceSelection = nil }
        if let batch = deviceLibrary.batch {
            let old = Set(batch.files.filter { stalePin($0, batch.stamps[$0]) })
            if !old.isEmpty { deviceLibrary.batch?.remove(old) }
        }
        if !stale.isEmpty { ipaFolderRevision &+= 1 }
        return false
    }

    func monitorTrash(_ request: TrashRequest) async {
        while !Task.isCancelled && trashRequest?.id == request.id {
            let facts = await request.checkedFacts()
            guard !Task.isCancelled, trashRequest?.id == request.id else { return }
            guard validateTrash(request, facts: facts) else {
                refreshIPAReferences()
                return
            }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }

    func cancelTrash(_ request: TrashRequest) {
        guard trashRequest?.id == request.id else { return }
        if fileNotice?.trashID == request.id { noticeText = nil }
        trashRequest = nil
    }

    func invalidateHiddenTrash(on origin: Page) {
        guard page == origin, !invalidateChangedTrash() else { return }
        let pending: Bool
        if case .batchTrash = fileActions.pending { pending = true } else { pending = false }
        guard pending || trashRequest?.requiredSelection != nil else { return }
        if pending { fileActions.cancel() }
        if trashRequest?.requiredSelection != nil { trashRequest = nil }
        noticeText = "部分勾选项已隐藏，请显示全部并重新核对。"
    }

    func requestIPATrash(_ source: TrashSelection) {
        let snapshot = source.snapshot
        let deviceFilter = deviceLibrary
        guard store.canWriteRecords, !runner.busy, trashRequest == nil, isCurrentTrashSelection(source), !snapshot.files.isEmpty else { return }
        let request = fileActions.begin(.batchTrash(source))
        refreshIPAReferences()
        Task { @MainActor in
            let facts = await snapshot.checkedFacts()
            guard fileActions.finish(request), store.canWriteRecords, !runner.busy, trashRequest == nil else { return }
            guard isCurrentTrashSelection(source) else {
                selectionChangedNotice()
                return
            }
            if case .device = source, deviceLibrary != deviceFilter { return }
            var verified = snapshot
            guard !verified.discardChanged(facts), snapshot.expected.count == snapshot.files.count else {
                switch source {
                case .decrypt: selectedIPAs = verified
                case .device: deviceLibrary.batch = verified
                }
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
            trashRequest = makeTrashRequest(files: snapshot.files, expected: expected, requiredSelection: source)
        }
    }

    func trashSingleIPA(_ file: URL, displayedStamp: Core.FileStamp?) {
        guard store.canWriteRecords, !runner.busy, trashRequest == nil, page == .device || page == .decrypt else { return }
        fileActions.cancel()
        let origin = page
        refreshIPAReferences()
        let canonical = file.standardizedFileURL
        guard let displayedStamp else {
            ipaFolderRevision += 1
            selectionChangedNotice()
            return
        }
        let request = fileActions.begin(.singleTrash)
        Task { @MainActor in
            let verified = await Task.detached(priority: .userInitiated) {
                Core.verifiedSingleTrashStamp(for: canonical, displayed: displayedStamp)
            }.value
            guard fileActions.finish(request), store.canWriteRecords, !runner.busy, trashRequest == nil, page == origin else { return }
            guard let stamp = verified else {
                ipaFolderRevision += 1
                selectionChangedNotice()
                return
            }
            trashRequest = makeTrashRequest(files: [canonical], expected: [canonical.path: stamp], requiredSelection: nil)
        }
    }

    func makeTrashRequest(files: [URL], expected: [String: Core.FileStamp],
                          requiredSelection: TrashSelection?, skippedCount: Int = 0,
                          downloads: Set<DownloadedIPA.Identity> = [],
                          fallbackNames: [URL: (name: String, version: String?)] = [:]) -> TrashRequest {
        let items = files.map { file -> TrashPreviewItem in
            let canonical = file.standardizedFileURL
            let pinnedStamp = expected[canonical.path] ?? expected[file.path]
            let matchingEntry = ipaStatuses.pinnedEntry(for: canonical, stamp: pinnedStamp)
            let fallback = fallbackNames[canonical]
            let title = matchingEntry?.metadata.name ?? fallback?.name ?? canonical.deletingPathExtension().lastPathComponent
            let version = matchingEntry?.metadata.version ?? fallback?.version
            let bytes = matchingEntry?.metadata.bytes ?? pinnedStamp?.size ?? 0
            let badge: String? = {
                if let tag = matchingEntry?.metadata.permasignProfileTag { return "\(tag) 永签" }
                if matchingEntry?.status == .clear { return "已解密" }
                if matchingEntry?.status == .encrypted { return "未解密" }
                return nil
            }()
            return TrashPreviewItem(url: canonical, title: title, version: version, badge: badge, icon: matchingEntry?.icon, bytes: bytes)
        }
        return TrashRequest(page: page, items: items, expected: expected, requiredSelection: requiredSelection,
                            downloads: downloads, skippedCount: skippedCount)
    }

    func performConfirmedTrash(_ request: TrashRequest) {
        guard trashRequest?.id == request.id else { return }
        Task { @MainActor in
            // Keep the same sheet cancellable while the whole preview is
            // checked. A late reply cannot start a second or superseded move.
            let facts = await request.checkedFacts()
            guard trashRequest?.id == request.id else { return }
            guard validateTrash(request, facts: facts) else {
                refreshIPAReferences()
                return
            }
            trashRequest = nil
            #if DESK_TESTING
            let move: (@Sendable (URL) throws -> Void)? = testTrashMove
            #else
            let move: (@Sendable (URL) throws -> Void)? = nil
            #endif
            movingIPAStamps = request.expected.mapValues { TrashMovement(original: $0) }
            defer { movingIPAStamps.removeAll() }
            let outcome = await runner.trashFiles(request.items.map(\.url), expected: request.expected, move: move)
            switch outcome {
            case .success(let result):
                completeIPATrash(result)
            case .failure(let error):
                alertText = error.localizedDescription
            }
        }
    }

    struct ProcessingContext: Equatable {
        let selection: IPASelection
        let account: UUID
        let inputs: [URL]
        let verifyOnly: Bool
    }

    func currentProcessingContext(verifyOnly: Bool) -> ProcessingContext? {
        guard page == .decrypt, !runner.busy, !imports.pending, !hasHiddenSelection,
              store.canWriteRecords, store.canUseSelected, store.modelReady, let account = store.selected else { return nil }
        let inputs = verifyOnly ? inputIPAs : decryptableIPAs
        guard !inputs.isEmpty else { return nil }
        return ProcessingContext(selection: selectedIPAs, account: account, inputs: inputs, verifyOnly: verifyOnly)
    }

    func processSelectedIPAs(verifyOnly: Bool) {
        guard let original = currentProcessingContext(verifyOnly: verifyOnly),
              let model = store.profileURL, let first = original.inputs.first else { return }
        refreshIPAReferences()
        let snapshot = original.selection
        let accountID = original.account
        let inputs = original.inputs
        let batch = inputs.count > 1

        let destinationPlan: Core.SaveDestinationPlan?
        do {
            if verifyOnly {
                destinationPlan = nil
            } else if saveProcessedIPAsDirectly {
                guard let folder = downloadDirectory() else { return }
                destinationPlan = try Core.SaveDestinationPlan.captureDirectory(folder)
            } else if batch {
                let picker = NSOpenPanel()
                picker.directoryURL = defaultDownloadFolder
                picker.canChooseDirectories = true
                picker.canChooseFiles = false
                picker.canCreateDirectories = true
                picker.message = "选择批量解密后的 IPA 保存文件夹。"
                picker.prompt = "选择输出文件夹"
                guard picker.runModal() == .OK, let folder = picker.url else { return }
                destinationPlan = try Core.SaveDestinationPlan.captureDirectory(folder)
            } else {
                let picker = NSSavePanel()
                picker.directoryURL = defaultDownloadFolder
                picker.nameFieldStringValue = first.deletingPathExtension().lastPathComponent + ".decrypted.ipa"
                picker.allowedContentTypes = [UTType(filenameExtension: "ipa") ?? .data]
                guard picker.runModal() == .OK, let file = picker.url else { return }
                destinationPlan = try Core.SaveDestinationPlan.captureSingleSave(file, protecting: first)
            }
        } catch let error as DeskError {
            noticeText = error.localizedDescription
            return
        } catch {
            alertText = error.localizedDescription
            return
        }

        let reportFolder = store.root.appendingPathComponent("Reports/\(accountID.uuidString)")
        Task { @MainActor in
            let facts = await snapshot.checkedFacts()
            var checked = snapshot
            guard !checked.discardChanged(facts), currentProcessingContext(verifyOnly: verifyOnly) == original else {
                refreshIPAReferences()
                noticeText = "所选文件、可处理范围或账户已变化，请核对后重新操作。"
                return
            }
            if destinationPlan != nil {
                do { try Core.privateDirectory(reportFolder) }
                catch { alertText = error.localizedDescription; return }
            }
            guard let batchToken = runner.beginBatch(verifyOnly ? "正在验证 IPA" : "正在解密 IPA", files: inputs) else { return }
            completionNotice = nil
            var completed = 0
            var cancelled = false
            var abandonedSingleSave = false
            var issues: [String] = []
            var outputs: [URL] = []
            var batchCandidates: [Core.BatchPublicationCandidate] = []
            var deferredSaves: [Core.DeferredBatchSaveItem] = []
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
                        case .directory(let folder, let dirStamp):
                            return try unusedDecryptedTarget(for: input, in: folder, pinnedParent: dirStamp)
                        case .singleTarget(let captured):
                            return captured
                        }
                    }
                    if let target { runner.protectDiagnosticFile(target.url) }
                    let stage = try target.map { try WorkStage.create(beside: $0.url, writer: store.jobWriter, accountID: accountID) }
                    var deferStageCleanup = false
                    defer {
                        if let stage, !deferStageCleanup {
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
                        guard let producedStamp = try Core.fileStamp(stage.ipa) else {
                            throw DeskError("未找到生成的临时 IPA 输出文件。")
                        }
                        deferStageCleanup = true
                        let suggestedOutputName = target.url.lastPathComponent
                        var registrationIssue: Error?
                        do {
                            try stage.markAwaitingSave(
                                input: input,
                                inputName: input.lastPathComponent,
                                inputStamp: fact.stamp,
                                suggestedOutputName: suggestedOutputName,
                                sourceStamp: producedStamp
                            )
                        } catch {
                            registrationIssue = error
                        }
                        let rawReport: Data?
                        let reportReadErr: Error?
                        do {
                            rawReport = try Data(contentsOf: stage.report)
                            reportReadErr = nil
                        } catch {
                            rawReport = nil
                            reportReadErr = error
                        }
                        if batch {
                            let outcome = await runner.savePublication(to: target.url) {
                                try target.publishFile(stage.ipa, protecting: input,
                                                       forbidding: [stage.directory], expectedSource: producedStamp)
                            }
                            switch outcome {
                            case .success(let publication):
                                stage.markReadyForCleanup()
                                deferStageCleanup = false
                                batchCandidates.append(Core.BatchPublicationCandidate(
                                    input: input,
                                    publication: publication,
                                    reportData: rawReport,
                                    reportReadError: reportReadErr
                                ))
                            case .failure(let error):
                                if let registrationIssue {
                                    runner.recordBatchFailure("登记 \(input.lastPathComponent) 待保存状态失败", detail: registrationIssue.localizedDescription)
                                    issues.append("\(input.lastPathComponent)：待保存登记写入失败，已在原盘临时目录保留完成凭据（\(registrationIssue.localizedDescription)）。")
                                }
                                let failureDetail = registrationIssue.map {
                                    "\(error.localizedDescription)（待保存登记写入异常：\($0.localizedDescription)）"
                                } ?? error.localizedDescription
                                let deferredItem = (try? Core.DeferredBatchSaveItem.register(
                                    input: input,
                                    inputStamp: fact.stamp,
                                    suggestedOutputName: suggestedOutputName,
                                    stage: stage,
                                    failedTarget: target,
                                    lastError: failureDetail,
                                    sourceStamp: producedStamp,
                                    alreadyRegistered: registrationIssue == nil
                                )) ?? Core.DeferredBatchSaveItem(
                                    input: input,
                                    stage: stage,
                                    failedTarget: target,
                                    lastError: failureDetail,
                                    sourceStamp: producedStamp,
                                    inputStamp: fact.stamp,
                                    suggestedOutputName: suggestedOutputName
                                )
                                deferredSaves.append(deferredItem)
                                continue
                            }
                        } else {
                            guard let publication = await publishCompletedIPA(stage.ipa, destination: target,
                                                                              protecting: input, forbidding: [stage.directory],
                                                                              expectedSource: producedStamp) else {
                                if case .online = stage.stageAvailability() {
                                    stage.markReadyForCleanup()
                                    deferStageCleanup = false
                                } else if let registrationIssue {
                                    issues.append("\(input.lastPathComponent)：原保存目录离线且登记写入失败，已在临时目录保留完成凭据（\(registrationIssue.localizedDescription)）。")
                                }
                                abandonedSingleSave = true
                                continue
                            }
                            stage.markReadyForCleanup()
                            deferStageCleanup = false
                            batchCandidates.append(Core.BatchPublicationCandidate(
                                input: input,
                                publication: publication,
                                reportData: rawReport,
                                reportReadError: reportReadErr
                            ))
                        }
                    } else {
                        completed += 1
                    }
                } catch {
                    runner.recordBatchFailure("处理 \(input.lastPathComponent) 失败", detail: error.localizedDescription)
                    issues.append("\(input.lastPathComponent)：\(error.localizedDescription)")
                }
            }

            if !deferredSaves.isEmpty {
                let recovered = await Core.recoverDeferredBatchSaves(
                    deferredSaves,
                    resolveTarget: { itemInput, folder, dirStamp in
                        try unusedDecryptedTarget(for: itemInput, in: folder, pinnedParent: dirStamp)
                    },
                    commitSave: { target, stagedIPA, itemInput, forbidden, expectedSource in
                        await runner.savePublication(to: target.url) {
                            try target.publishFile(stagedIPA, protecting: itemInput,
                                                   forbidding: forbidden, expectedSource: expectedSource)
                        }
                    },
                    decide: { remaining in promptBatchSaveRecovery(remaining) },
                    invalid: { failure in presentInvalidSaveLocation(failure) }
                )
                for entry in recovered.saved {
                    batchCandidates.append(Core.BatchPublicationCandidate(
                        input: entry.item.input,
                        publication: entry.publication,
                        reportData: entry.reportData,
                        reportReadError: entry.reportReadError
                    ))
                }
                for abandoned in recovered.abandoned {
                    runner.recordBatchFailure("放弃保存 \(abandoned.input.lastPathComponent)", detail: abandoned.lastError)
                    issues.append("\(abandoned.input.lastPathComponent)：未保存（\(abandoned.lastError)）。")
                }
                for failed in recovered.failed {
                    runner.recordBatchFailure("恢复保存 \(failed.item.input.lastPathComponent) 失败", detail: failed.error.localizedDescription)
                    issues.append(failed.error.localizedDescription)
                }
                for failure in recovered.cleanupFailures {
                    runner.recordBatchFailure("清理 \(failure.input.lastPathComponent) 临时目录失败", detail: failure.error.localizedDescription)
                    issues.append("\(failure.input.lastPathComponent)：临时目录清理失败。")
                }
                if !recovered.abandoned.isEmpty {
                    runner.abandonSave()
                }
            }

            if !batchCandidates.isEmpty {
                let finalized = Core.finalizeBatchPublications(batchCandidates, accountID: accountID, reportFolder: reportFolder)
                store.refreshPendingReportsCount()
                completed += finalized.verifiedURLs.count
                outputs.append(contentsOf: finalized.verifiedURLs)
                for unverified in finalized.unverified {
                    let message = "已写入，当前位置无法确认（保存后目标文件发生变化，请在 Finder 中检查 \(unverified.url.lastPathComponent)）。"
                    runner.recordBatchFailure("复核 \(unverified.input.lastPathComponent) 输出失败", detail: message)
                    issues.append("\(unverified.input.lastPathComponent)：\(message)")
                }
                for failure in finalized.reportFailures {
                    if failure.pendingReportSaved {
                        runner.recordBatchFailure("写入 \(failure.savedURL.lastPathComponent) 解密报告失败", detail: failure.error.localizedDescription)
                        let retryNote = "（报告已暂存在账户私有目录，解除限制后可在「账户与模型」点击「重试归档」或放弃）"
                        issues.append("\(failure.savedURL.lastPathComponent)：已保存，报告写入失败\(retryNote)。\(failure.error.localizedDescription)")
                    } else if let reportBytes = failure.retryableReportData {
                        switch recoverUnpersistedArchivedReport(failure, reportBytes: reportBytes,
                                                                accountID: accountID, reportFolder: reportFolder) {
                        case .archived:
                            store.refreshPendingReportsCount()
                        case .savedToPending:
                            store.refreshPendingReportsCount()
                            runner.recordBatchFailure("写入 \(failure.savedURL.lastPathComponent) 解密报告失败", detail: failure.error.localizedDescription)
                            issues.append("\(failure.savedURL.lastPathComponent)：已保存，正式目录不可写，报告已暂存在账户私有目录（可在「账户与模型」点击「重试归档」）。")
                        case .exportedToFile(let exportedURL):
                            runner.recordBatchFailure("正式目录与待归档目录写入解密报告失败", detail: failure.error.localizedDescription)
                            issues.append("\(failure.savedURL.lastPathComponent)：已保存，账户报告目录不可写，已另存解密报告至 \(exportedURL.path)。")
                        case .abandoned(let dualError):
                            runner.recordBatchFailure("写入 \(failure.savedURL.lastPathComponent) 解密报告失败（未暂存）", detail: dualError)
                            issues.append("\(failure.savedURL.lastPathComponent)：已保存，正式报告目录与待归档目录均写入失败，报告未能暂存。\(dualError)")
                        }
                    } else {
                        runner.recordBatchFailure("写入 \(failure.savedURL.lastPathComponent) 解密报告失败", detail: failure.error.localizedDescription)
                        issues.append("\(failure.savedURL.lastPathComponent)：已保存，报告写入失败（无可用待归档数据）。\(failure.error.localizedDescription)")
                    }
                }
            }

            ipaBatchPosition = nil
            runner.finishBatch(batchToken)

            var known = Set(recentIPAOutputs)
            recentIPAOutputs.append(contentsOf: outputs.filter { known.insert($0).inserted })
            if !verifyOnly { ipaFolderRevision += 1 }
            if cancelled || !issues.isEmpty {
                showBatchIssues(verifyOnly ? .verification : .save, completed: completed, total: inputs.count,
                                cancelled: cancelled, issues: issues)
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

    private enum UnpersistedReportResolution {
        case archived
        case savedToPending
        case exportedToFile(URL)
        case abandoned(String)
    }

    @MainActor
    private func recoverUnpersistedArchivedReport(
        _ failure: Core.ReportArchiveFailure,
        reportBytes: Data,
        accountID: UUID,
        reportFolder: URL
    ) -> UnpersistedReportResolution {
        let heldBackup = try? Core.ScopedTemporaryFile(
            writing: reportBytes,
            in: failure.savedURL.deletingLastPathComponent(),
            prefix: ".unfairplay-report-hold-",
            suffix: ".json"
        )
        defer { heldBackup?.cleanup() }

        var latestArchiveError = failure.error.localizedDescription
        var latestPendingError = failure.pendingSaveError?.localizedDescription ?? "无法写入待归档目录"

        while true {
            let dualDetail = "正式目录：\(latestArchiveError)\n待归档目录：\(latestPendingError)"
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "“\(failure.savedURL.lastPathComponent)”的解密报告未能归档或暂存"
            alert.informativeText = "IPA 已保存，但正式报告目录与账户待归档暂存目录均写入失败，报告尚未暂存到账户目录。\n\n\(dualDetail)\n\n可解除目录权限限制后立即重试，或将此解密报告另存到其他文件夹。"
            alert.addButton(withTitle: "重试归档")
            alert.addButton(withTitle: "另存报告…")
            alert.addButton(withTitle: "放弃此报告")

            switch alert.runModal() {
            case .alertFirstButtonReturn:
                let fileName = "\(failure.reportID.uuidString.lowercased()).json"
                do {
                    _ = try Core.writePreparedReportData(reportBytes, to: reportFolder, fileName: fileName)
                    return .archived
                } catch let archiveErr {
                    latestArchiveError = archiveErr.localizedDescription
                    do {
                        _ = try Core.savePendingArchivedReport(
                            id: failure.reportID,
                            accountID: accountID,
                            inputName: failure.input.lastPathComponent,
                            publication: failure.publication,
                            outputStamp: failure.outputStamp,
                            root: store.root,
                            reportFolder: reportFolder,
                            finalizedReportData: reportBytes
                        )
                        return .savedToPending
                    } catch let pendingErr {
                        latestPendingError = pendingErr.localizedDescription
                    }
                }
            case .alertSecondButtonReturn:
                let panel = NSSavePanel()
                panel.directoryURL = failure.savedURL.deletingLastPathComponent()
                panel.nameFieldStringValue = failure.savedURL.deletingPathExtension().lastPathComponent + ".report.json"
                panel.allowedContentTypes = [UTType.json]
                guard panel.runModal() == .OK, let destURL = panel.url else {
                    continue
                }
                runner.protectDiagnosticFile(destURL)
                do {
                    let target = try Core.OutputTarget(destURL)
                    let scoped = try Core.ScopedTemporaryFile(
                        writing: reportBytes,
                        in: destURL.deletingLastPathComponent(),
                        pinnedParent: target.parent,
                        prefix: ".report-export-",
                        suffix: ".json"
                    )
                    defer { scoped.cleanup() }
                    try target.commit(scoped.resolvedURL, expectedSource: scoped.createdStamp)
                    guard try Core.fileStamp(destURL) != nil else {
                        throw DeskError("另存报告后未能确认目标文件。")
                    }
                    return .exportedToFile(destURL)
                } catch {
                    presentInvalidSaveLocation(error)
                }
            default:
                return .abandoned("（正式目录：\(latestArchiveError)；待归档目录：\(latestPendingError)）")
            }
        }
    }

    private func unusedDecryptedTarget(for input: URL, in folder: URL,
                                       pinnedParent: Core.DirectoryStamp? = nil) throws -> Core.OutputTarget {
        let name = input.deletingPathExtension().lastPathComponent
        var index = 1
        while true {
            let suffix = index == 1 ? "" : "-\(index)"
            let target = try Core.OutputTarget(folder.appendingPathComponent("\(name)\(suffix).decrypted.ipa"),
                                               pinnedParent: pinnedParent)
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

struct TrashMovement {
    let original: Core.FileStamp
    var reimported: Core.FileStamp?

    // Importing a still-pending item before it moves must not leave a ghost
    // record. Only a verified file at its final path can supersede cleanup.
    func keepsImport(at current: Core.FileStamp?) -> Bool {
        reimported?.matchesIPA(current) == true
    }
}

struct TrashRequest: Identifiable {
    let id = UUID()
    let page: Page
    let items: [TrashPreviewItem]
    let expected: [String: Core.FileStamp]
    let requiredSelection: TrashSelection?
    let downloads: Set<DownloadedIPA.Identity>
    let skippedCount: Int

    func checkedFacts() async -> [URL: IPAFileFact] {
        let files = Set(items.map(\.url))
        return await Task.detached(priority: .userInitiated) {
            Dictionary(uniqueKeysWithValues: files.map { ($0, IPAFileFact.read($0)) })
        }.value
    }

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
                Text("文件将移入系统废纸篓，清空前可从那里放回。账户档案、模型与已保存的解密报告不受影响。")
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
                                Text(item.url.path)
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
