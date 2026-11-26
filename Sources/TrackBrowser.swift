import SwiftUI
import UIKit

struct TrackBrowser: View {
    let library: TrackLibrary
    let deckNumber: Int
    let compact: Bool
    let played: Set<UUID>
    let loading: Bool
    let close: () -> Void
    let addFolder: () -> Void
    let relink: (UUID) -> Void
    let select: (UUID) -> Void

    @State private var sort: Sort = .title
    @State private var filter: PlayedFilter = .all
    @State private var folder: UUID?

    private enum Sort: String, CaseIterable, Identifiable {
        case title = "Title A–Z", artist = "Artist A–Z", bpm = "BPM low to high"
        var id: Self { self }

        var shortLabel: String {
            switch self {
            case .title: "Title"
            case .artist: "Artist"
            case .bpm: "BPM"
            }
        }
    }

    private enum PlayedFilter: String, CaseIterable, Identifiable {
        case all = "All", played = "Played", unplayed = "Unplayed"
        var id: Self { self }
    }

    private var visibleRows: [LibraryRow] {
        library.rows.filter { row in
            if let folder, !row.track.locations.contains(where: { $0.folderID == folder }) { return false }
            switch filter {
            case .all: return true
            case .played: return played.contains(row.id)
            case .unplayed: return !played.contains(row.id)
            }
        }.sorted { lhs, rhs in
            switch sort {
            case .title: break
            case .artist:
                let order = (lhs.analysis?.artist ?? "").localizedStandardCompare(rhs.analysis?.artist ?? "")
                if order != .orderedSame { return order == .orderedAscending }
            case .bpm:
                let left = lhs.analysis?.bpm ?? Int.max
                let right = rhs.analysis?.bpm ?? Int.max
                if left != right { return left < right }
            }
            let title = lhs.title.localizedStandardCompare(rhs.title)
            if title != .orderedSame { return title == .orderedAscending }
            return lhs.track.path < rhs.track.path
        }
    }

    var body: some View {
        let insets = Faceplate.deckInsets(compact: compact)
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 8) {
                Faceplate.deckTitle("Deck \(deckNumber) / Library")
                    .padding(.top, insets.top)
                Spacer(minLength: 0)
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 38, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close track library")
                .disabled(loading)
            }
            .padding(.leading, insets.leading)
            .background(Faceplate.headerGray)

            HStack(spacing: 13) {
                Menu {
                    Picker("Played filter", selection: $filter) {
                        ForEach(PlayedFilter.allCases) { Text($0.rawValue).tag($0) }
                    }
                } label: {
                    Label(filter.rawValue, systemImage: "line.3.horizontal.decrease")
                }
                .accessibilityLabel("Filter played tracks")

                Menu {
                    Picker("Sort by", selection: $sort) {
                        ForEach(Sort.allCases) { Text($0.rawValue).tag($0) }
                    }
                } label: {
                    Label(sort.shortLabel, systemImage: "arrow.up.arrow.down")
                }
                .accessibilityLabel("Sort tracks")

                if library.folders.count > 1 {
                    Menu {
                        Picker("Folder", selection: $folder) {
                            Text("All folders").tag(UUID?.none)
                            ForEach(library.folders) { item in Text(item.name).tag(Optional(item.id)) }
                        }
                    } label: {
                        Label(library.folders.first(where: { $0.id == folder })?.name ?? "Folder", systemImage: "folder")
                            .lineLimit(1)
                    }
                    .accessibilityLabel("Filter by folder")
                }
                Spacer(minLength: 0)
            }
            .font(Faceplate.label(10, weight: .semibold))
            .lineLimit(1)
            .padding(.horizontal, 9)
            .frame(minHeight: 29)
            .background(Faceplate.plate)

            if loading || library.isScanning || library.isAnalyzing {
                Text(loading ? "Loading track…" : library.isScanning ? "Scanning folders…" : "Analyzing tracks…")
                    .font(Faceplate.label(10))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Faceplate.headerGray)
            }

            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(library.folders.filter { !$0.available }) { folder in
                        Button { relink(folder.id) } label: {
                            Label("Relink \(folder.name)", systemImage: "folder.badge.questionmark")
                                .font(Faceplate.label(11, weight: .semibold))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(9)
                                .background(Faceplate.key)
                        }
                        .buttonStyle(.plain)
                    }
                    let rows = visibleRows
                    if rows.isEmpty && !library.isScanning {
                        if library.folders.isEmpty {
                            Button(action: addFolder) {
                                Label("Import a folder", systemImage: "folder.badge.plus")
                                    .font(Faceplate.label(12, weight: .semibold))
                                    .padding(10)
                                    .background(Faceplate.key)
                                    .overlay { Rectangle().strokeBorder(Faceplate.caseLine) }
                            }
                            .buttonStyle(.plain)
                            .padding(12)
                        } else {
                            Text("No matching tracks")
                                .font(Faceplate.label())
                                .padding(12)
                        }
                    }
                    ForEach(rows) { row in
                        trackRow(row)
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .foregroundStyle(Faceplate.ink)
        .background(Faceplate.metal)
        .clipped()
        .overlay {
            GeometryReader { geometry in
                // The deck header already draws the top edge.
                Path { border in
                    let right = geometry.size.width - 0.5
                    let bottom = geometry.size.height - 0.5
                    border.move(to: CGPoint(x: 0.5, y: 0))
                    border.addLine(to: CGPoint(x: 0.5, y: bottom))
                    border.addLine(to: CGPoint(x: right, y: bottom))
                    border.addLine(to: CGPoint(x: right, y: 0))
                }
                .stroke(Faceplate.caseLine, lineWidth: 1)
            }
            .allowsHitTesting(false)
        }
    }

    private func trackRow(_ row: LibraryRow) -> some View {
        let unavailable = !row.track.available || row.analysis?.failure != nil
        return Button {
            select(row.id)
        } label: {
            HStack(spacing: 8) {
                artwork(row.analysis?.artwork)
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.title).font(Faceplate.label(11, weight: .semibold))
                    if let artist = row.analysis?.artist {
                        Text(artist).font(Faceplate.label(10)).foregroundStyle(Faceplate.caseLine)
                    }
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                if played.contains(row.id) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 19, height: 16)
                        .background(Faceplate.caseLine)
                        .accessibilityLabel("Played")
                }
                VStack(alignment: .trailing, spacing: 2) {
                    Text(row.analysis?.bpm.map { "\($0) BPM" } ?? "— BPM")
                        .font(Faceplate.label(10, weight: .semibold))
                    if unavailable {
                        Text("Unavailable")
                            .font(Faceplate.label(9))
                    } else if library.prioritizing.contains(row.id) {
                        Text("Analyzing")
                            .font(Faceplate.label(9))
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 9)
            .frame(minHeight: 39)
            .contentShape(Rectangle())
            .background(Faceplate.key)
            .overlay(alignment: .bottom) {
                Rectangle().fill(Faceplate.caseLine.opacity(0.45)).frame(height: 1)
                    .allowsHitTesting(false)
            }
        }
        .buttonStyle(.plain)
        .disabled(loading || unavailable)
    }

    private func artwork(_ data: Data?) -> some View {
        Group {
            if let data, let image = UIImage(data: data) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "music.note")
                    .font(.system(size: 11))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .foregroundStyle(Faceplate.screenMuted)
            }
        }
        .frame(width: 27, height: 27)
        .background(Faceplate.screen)
        .clipped()
        .accessibilityHidden(true)
    }
}
