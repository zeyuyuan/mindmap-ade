import AppKit
import MindMapCore
import SwiftUI

/// Personal history lives outside the shared board. One multi-selection action counts once.
final class MarkerUsage {
    struct Use: Codable {
        let id: UUID
        let date: Date
        let marker: NodeMarker
    }
    static let shared = MarkerUsage(defaults: .standard)
    private let defaults: UserDefaults
    private let key = "nodeMarkerUsage.v1"
    private var uses: [Use]
    init(defaults: UserDefaults) {
        self.defaults = defaults
        uses = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([Use].self, from: $0) } ?? []
    }
    func record(_ markers: [NodeMarker]) -> [Use] {
        let added = markers.map { Use(id: UUID(), date: Date(), marker: $0) }
        add(added)
        return added
    }
    func add(_ added: [Use]) {
        guard !added.isEmpty else { return }
        uses.append(contentsOf: added)
        if uses.count > 128 { uses.removeFirst(uses.count - 128) }
        save()
    }
    func remove(_ entries: [Use]) {
        guard !entries.isEmpty else { return }
        let ids = Set(entries.map(\.id))
        uses.removeAll { ids.contains($0.id) }
        save()
    }
    private func save() { if let data = try? JSONEncoder().encode(uses) { defaults.set(data, forKey: key) } }

    func suggestions(board: MindMapBoard, icons: Bool, now: Date = Date()) -> [NodeMarker] {
        let defaults: [NodeMarker] = [.priority(.p1), .tag(.standard(.verify)), .tag(.standard(.blocked))]
        var scores: [NodeMarker: Double] = [:]
        var order = defaults
        for entry in uses.reversed() {
            switch entry.marker {
            case .icon where !icons: continue
            case .tag(let tag) where tag.isCustom && !board.customTags.contains(tag): continue
            default: break
            }
            if scores[entry.marker] == nil && !defaults.contains(entry.marker) { order.append(entry.marker) }
            scores[entry.marker, default: 0] += pow(0.5, max(0, now.timeIntervalSince(entry.date)) / (14 * 86400))
        }
        return Array(order.sorted { scores[$0, default: 0] > scores[$1, default: 0] }.prefix(3))
    }
}

struct MarkerPicker: View {
    let session: BoardSession
    let selection: Set<UUID>
    let permitsIcons: Bool
    let select: (NodeMarker?, MarkerCategory) -> Void
    @State private var category: MarkerCategory
    @State private var query = ""

    init(
        session: BoardSession, selection: Set<UUID>, category: MarkerCategory, permitsIcons: Bool,
        select: @escaping (NodeMarker?, MarkerCategory) -> Void
    ) {
        self.session = session
        self.selection = selection
        self.permitsIcons = permitsIcons
        self.select = select
        _category = State(initialValue: category)
    }

    var body: some View {
        let _ = session.revision
        let board = session.board
        let counts = selectionCounts(in: board)
        VStack(spacing: CanvasStyle.formSpacing) {
            Picker("Markers", selection: $category) {
                ForEach(MarkerCategory.allCases.filter { $0 != .icon || permitsIcons }, id: \.self) { category in
                    Text(category.title).tag(category)
                }
            }
            .pickerStyle(.segmented)
            .controlSize(.small)
            .tint(Color(nsColor: .secondaryLabelColor))
            .labelsHidden()
            .frame(maxWidth: .infinity)
            switch category {
            case .tag: tags(in: board, counts: counts)
            case .priority: choices(NodePriority.allCases.map(NodeMarker.priority), counts: counts)
            case .icon: choices(MarkerIcon.allCases.map(NodeMarker.icon), counts: counts)
            }
        }
        .padding(MarkerGeometry.pickerInset)
        .frame(width: CanvasStyle.commandPickerWidth)
    }

    private func selectionCounts(in board: MindMapBoard) -> [NodeMarker: Int] {
        var counts: [NodeMarker: Int] = [:]
        for id in selection {
            guard let markers = board.nodes[id]?.markers else { continue }
            if let priority = markers.priority { counts[.priority(priority), default: 0] += 1 }
            for icon in markers.icons { counts[.icon(icon), default: 0] += 1 }
            for tag in markers.tags { counts[.tag(tag), default: 0] += 1 }
        }
        return counts
    }

    private func tags(in board: MindMapBoard, counts: [NodeMarker: Int]) -> some View {
        let needle = NodeTag.normalized(query)
        let tags = board.availableTags.filter { tag in
            needle.isEmpty || tag.aliases.contains { NodeTag.normalized($0).contains(needle) }
        }
        let newName = !needle.isEmpty && board.tag(named: query) == nil ? NodeTag.customName(query) : nil
        let rowCount = max(1, tags.count + (newName == nil ? 0 : 1))
        return VStack(spacing: CanvasStyle.formSpacing) {
            CanvasSearchField(
                query: $query, placeholder: "Find or create a tag", accessibilityLabel: "Find or create a tag",
                submit: { applyQuery(in: board) }
            )
            .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(tags, id: \.self) { tag in
                        let marker = NodeMarker.tag(tag)
                        let count = counts[marker, default: 0]
                        MarkerChoice(title: tag.name, count: count, total: selection.count) {
                            select(marker, .tag)
                        } label: {
                            HStack(spacing: CanvasStyle.formSpacing) {
                                artwork(marker)
                                Text(verbatim: tag.name).lineLimit(1)
                                Spacer(minLength: CanvasStyle.formCompactSpacing)
                                if count > 0 {
                                    Image(systemName: count == selection.count ? "checkmark" : "minus")
                                        .font(.caption.weight(.semibold)).foregroundStyle(.tint)
                                }
                            }
                            .padding(.horizontal, CanvasStyle.formSpacing)
                            .frame(maxWidth: .infinity, minHeight: MarkerGeometry.pickerRowHeight)
                        }
                    }
                    if let newName {
                        Button {
                            applyQuery(in: board)
                        } label: {
                            Label("Create “\(newName)”", systemImage: "plus")
                                .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.borderless).padding(.horizontal, CanvasStyle.formSpacing)
                        .frame(height: MarkerGeometry.pickerRowHeight)
                    } else if tags.isEmpty {
                        Text("No matching tags").foregroundStyle(.secondary).frame(
                            height: MarkerGeometry.pickerRowHeight)
                    }
                }
            }
            .frame(height: min(CanvasStyle.formMaximumBodyHeight, CGFloat(rowCount) * MarkerGeometry.pickerRowHeight))
        }
    }

    private func applyQuery(in board: MindMapBoard) {
        guard let tag = board.tag(named: query, creating: true) else { return }
        if !selection.allSatisfy({ board.nodes[$0]?.markers.tags.contains(tag) == true }) { select(.tag(tag), .tag) }
        query = ""
    }

    private func choices(_ markers: [NodeMarker], counts: [NodeMarker: Int]) -> some View {
        let gap = MarkerGeometry.gap
        let columns = Array(repeating: GridItem(.flexible(), spacing: gap), count: 4)
        return VStack(spacing: CanvasStyle.formSpacing) {
            LazyVGrid(columns: columns, spacing: gap) {
                ForEach(markers, id: \.self) { marker in
                    let count = counts[marker, default: 0]
                    MarkerChoice(title: marker.label, count: count, total: selection.count, tile: true) {
                        select(marker, marker.category)
                    } label: {
                        if case .priority(let priority) = marker {
                            VStack(spacing: gap) {
                                artwork(marker)
                                Text(priority.title).font(.caption).lineLimit(1)
                            }
                            .padding(.vertical, CanvasStyle.formSpacing).frame(maxWidth: .infinity)
                        } else {
                            artwork(marker)
                                .frame(maxWidth: .infinity, minHeight: MarkerGeometry.iconCellHeight)
                        }
                    }
                }
            }
            if markers.contains(where: { counts[$0] != nil }) {
                Divider()
                HStack {
                    Spacer()
                    Button(category == .priority ? "Clear Priority" : "Clear Icons") { select(nil, category) }
                        .controlSize(.small).buttonStyle(.borderless)
                }
            }
        }
    }

    private func artwork(_ marker: NodeMarker) -> some View {
        Image(
            nsImage: MarkerArtwork.image(
                marker, size: CGSize(width: MarkerGeometry.pickerGlyph, height: MarkerGeometry.pickerGlyph))
        )
        .accessibilityHidden(true)
    }
}

private struct MarkerChoice<Label: View>: View {
    let title: String
    let count: Int
    let total: Int
    var tile = false
    let action: () -> Void
    @ViewBuilder let label: () -> Label
    @State private var hovered = false

    var body: some View {
        let selected = count > 0
        let shape = RoundedRectangle(
            cornerRadius: tile ? MarkerGeometry.choiceRadius : MarkerGeometry.gap, style: .continuous)
        Button(action: action) {
            label()
                .background {
                    if hovered { shape.fill(.primary.opacity(CanvasStyle.selectionOpacity)) }
                }
                .overlay(alignment: .bottom) {
                    if tile && selected {
                        Canvas { context, size in
                            for rect in MarkerGeometry.selectionSegments(
                                in: CGRect(origin: .zero, size: size), mixed: count < total)
                            {
                                context.fill(
                                    Path(roundedRect: rect, cornerRadius: size.height / 2), with: .color(.accentColor))
                            }
                        }
                        .frame(width: MarkerGeometry.selectionMark.width, height: MarkerGeometry.selectionMark.height)
                        .padding(.bottom, MarkerGeometry.gap / 2)
                        .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(title)
        .accessibilityLabel(title)
        .accessibilityValue(selected ? (count == total ? "Selected" : "Mixed") : "")
        .accessibilityAddTraits(selected && count == total ? .isSelected : [])
    }
}
