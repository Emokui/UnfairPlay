import SwiftUI

struct IPAFilterButton: View {
    let title: String
    let count: Int
    let active: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title).font(.system(size: 12, weight: active ? .semibold : .medium))
                Text("\(count)")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(active ? DeskAppearance.accent : Color.secondary)
            }
            .fixedSize()
            .padding(.horizontal, 9).padding(.vertical, 5)
            .foregroundStyle(active ? DeskAppearance.accent : Color.primary)
            .background(active ? DeskAppearance.accent.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

// Manual references are independent from the scanned directory and download history.
@MainActor struct ManualIPAEntries {
    let files: Set<URL>
    let enabled: Bool
    let forget: (URL) -> Void

    @ViewBuilder func removeButton(for file: URL) -> some View {
        if files.contains(file) {
            Button("从列表移除，保留原文件") { forget(file) }
                .disabled(!enabled)
        }
    }

    @ViewBuilder var menu: some View {
        if !files.isEmpty {
            Divider()
            Menu("移除手动添加的记录") {
                Text("仅移除记录，保留原文件")
                ForEach(files.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }, id: \.self) { file in
                    Button(file.path) { forget(file) }
                }
            }.disabled(!enabled)
        }
    }
}

struct IPAListOptions: View {
    @Binding var sort: String
    @Binding var compact: Bool
    var grouped: Binding<Bool>? = nil
    let manual: ManualIPAEntries
    let refresh: () -> Void

    var body: some View {
        Menu {
            Picker("排序方式", selection: $sort) {
                ForEach(IPASortOrder.allCases, id: \.rawValue) { order in
                    Text(order.label).tag(order.rawValue)
                }
            }.pickerStyle(.inline)
            Divider()
            if let grouped { Toggle("按状态分组", isOn: grouped) }
            Toggle("紧凑列表", isOn: $compact)
            Button("重新读取 IPA", action: refresh)
            manual.menu
        } label: {
            Image(systemName: "slider.horizontal.3").font(.system(size: 13)).frame(width: 24, height: 24)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("列表选项 · \((IPASortOrder(rawValue: sort) ?? .recent).label)")
    }
}

struct IPALibraryFileLabel: View {
    let file: URL
    let entry: IPAStatusEntry?
    let detail: String?
    let external: Bool
    let compact: Bool

    var body: some View {
        let metadata = entry?.metadata
        let title = metadata?.name ?? file.deletingPathExtension().lastPathComponent
        let secondary = [
            metadata?.bundleID.flatMap { $0.isEmpty ? nil : $0 },
            detail,
            external ? file.path : file.lastPathComponent
        ].compactMap { $0 }
        let iconSize: CGFloat = compact ? 22 : 30
        HStack(spacing: 9) {
            Group {
                if let icon = entry?.icon {
                    Image(nsImage: icon).resizable().scaledToFit()
                } else {
                    Image(systemName: "doc.zipper")
                        .font(.system(size: compact ? 14 : 19, weight: .light))
                        .foregroundStyle(DeskAppearance.accent)
                }
            }
            .frame(width: iconSize, height: iconSize)
            .clipShape(RoundedRectangle(cornerRadius: compact ? 5 : 7))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title).font(.system(size: 12, weight: .medium))
                        .lineLimit(1).truncationMode(.middle).layoutPriority(1)
                    if let version = metadata?.version, !version.isEmpty {
                        Text(version).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    if compact {
                        Text(file.lastPathComponent)
                            .font(.system(size: 10.5)).foregroundStyle(.tertiary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                if !compact {
                    Text(secondary.joined(separator: " · "))
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
        }
    }
}

struct IPALibrarySize: View {
    let bytes: Int64?

    var body: some View {
        Text(bytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "—")
            .font(.system(size: 10.5).monospacedDigit())
            .foregroundStyle(.secondary)
            .frame(width: 66, alignment: .trailing)
            .lineLimit(1)
    }
}

struct IPASelectionSummary: View {
    let selection: IPASelection
    let hidden: Int
    let showAll: () -> Void
    let clear: () -> Void

    var body: some View {
        if hidden > 0 {
            Button(action: showAll) {
                Label("显示全部（隐藏 \(hidden) 份）", systemImage: "exclamationmark.circle")
                    .foregroundStyle(.orange)
            }
            .buttonStyle(.plain)
            .help("已保留隐藏的勾选。显示全部并核对后才能继续操作。")
        }
        let bytes = selection.stamps.values.reduce(Int64(0)) { $0 + max(0, $1.size) }
        Text("已选 \(selection.files.count) 份 · \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))")
            .foregroundStyle(DeskAppearance.accent).fontWeight(.medium).lineLimit(1)
        Button("清空选择", action: clear)
    }
}
