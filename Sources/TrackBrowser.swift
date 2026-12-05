import SwiftUI
import UIKit

struct TrackBrowser: View {
    let library: TrackLibrary
    let player: DeckPlayer
    let deckNumber: Int?
    let compact: Bool
    var headerMargins = EdgeInsets()
    let loading: Bool
    let close: () -> Void
    let emptyAction: () -> Void
    let relink: (UUID) -> Void
    let select: ((UUID) -> Void)?
    var openSampler: (() -> Void)? = nil
    var assignSample: ((URL) -> Void)? = nil

    @State private var selectedSort: Sort = .manual
    @State private var filter: PlayedFilter = .all
    @State private var folder: UUID?
    @State private var saving = false
    @State private var samplesOnly = false

    private var played: Set<UUID> { player.playedTracks }

    private enum Sort: String, CaseIterable, Identifiable {
        case title = "Title A–Z", artist = "Artist A–Z", bpm = "BPM low to high", manual = "Manual"
        var id: Self { self }

        var shortLabel: String {
            switch self {
            case .title: "Title"
            case .artist: "Artist"
            case .bpm: "BPM"
            case .manual: "Manual"
            }
        }
    }

    private enum PlayedFilter: String, CaseIterable, Identifiable {
        case all = "All", played = "Played", unplayed = "Unplayed"
        var id: Self { self }
    }

    private var visibleRows: [LibraryRow] {
        orderedRows(sort: selectedSort, filter: filter, folder: folder)
    }

    private func orderedRows(sort: Sort, filter: PlayedFilter = .all, folder: UUID? = nil) -> [LibraryRow] {
        let source = sort == .manual ? library.rowsInManualOrder : library.rows
        let rows = source.filter { row in
            if samplesOnly && !isSample(row) { return false }
            if let folder, !row.track.locations.contains(where: { $0.folderID == folder }) { return false }
            switch filter {
            case .all: return true
            case .played: return played.contains(row.id)
            case .unplayed: return !played.contains(row.id)
            }
        }
        if sort == .manual { return rows }
        return rows.sorted { lhs, rhs in
            switch sort {
            case .title, .manual: break
            case .artist:
                let order = (lhs.analysis?.artist ?? "").localizedStandardCompare(rhs.analysis?.artist ?? "")
                if order != .orderedSame { return order == .orderedAscending }
            case .bpm:
                let left = lhs.analysis?.bpm ?? Int.max
                let right = rhs.analysis?.bpm ?? Int.max
                if left != right { return left < right }
            }
            return lhs.titlePrecedes(rhs)
        }
    }

    @ViewBuilder
    var body: some View {
        if let deckNumber {
            deckBrowser(deckNumber)
        } else {
            libraryPage
        }
    }

    private func deckBrowser(_ deckNumber: Int) -> some View {
        let insets = Faceplate.deckInsets(compact: compact)
        return VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 8) {
                Faceplate.deckTitle("Library")
                    .padding(.top, insets.top)
                    .accessibilityLabel("Track library for deck \(deckNumber)")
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

            filters
            results
        }
        .foregroundStyle(Faceplate.ink)
        .background(Faceplate.metal)
        .clipped()
        .overlay {
            GeometryReader { geometry in
                // The player header already draws the top edge.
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

    private var libraryPage: some View {
        VStack(spacing: 0) {
            PlayerHeader(
                player: player, margins: headerMargins,
                actionTitle: "Close", actionLabel: "Close library", action: close
            )

            VStack(spacing: 0) {
                filters
                results
            }
            .frame(maxWidth: 560, maxHeight: .infinity)
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(Faceplate.ink)
        .background(Faceplate.metal.ignoresSafeArea())
        .accessibilityAction(.escape, close)
    }

    private func move(_ rows: [LibraryRow], from source: IndexSet, to destination: Int) {
        guard !saving else { return }
        let visible = Set(rows.map(\.id))
        let fullOrder = orderedRows(sort: .manual).map(\.id)
        var moved = fullOrder.filter(visible.contains)
        guard moved == rows.map(\.id) else { return }
        moved.move(fromOffsets: source, toOffset: destination)
        var replacements = moved.makeIterator()
        // Reorder the visible tracks in their existing slots when a filter is active.
        let order = fullOrder.map { visible.contains($0) ? replacements.next() ?? $0 : $0 }
        guard order != fullOrder else { return }
        saving = true
        Task {
            _ = await library.saveManualOrder(order)
            saving = false
        }
    }

    private func isSample(_ row: LibraryRow) -> Bool {
        SampleFiles.contains(URL(fileURLWithPath: row.track.path))
    }

    private var filters: some View {
        HStack(spacing: 13) {
            Button(samplesOnly ? "Clips ✓" : "Clips") {
                samplesOnly.toggle()
                folder = nil
            }
            .buttonStyle(.plain)
            .foregroundStyle(samplesOnly ? Faceplate.ink : Faceplate.caseLine)
            .accessibilityAddTraits(samplesOnly ? .isSelected : [])

            Menu {
                Picker("Played filter", selection: $filter) {
                    ForEach(PlayedFilter.allCases) { Text($0.rawValue).tag($0) }
                }
            } label: {
                Label(filter.rawValue, systemImage: "line.3.horizontal.decrease")
            }
            .accessibilityLabel("Filter played tracks")

            Menu {
                Picker("Sort by", selection: $selectedSort) {
                    ForEach(Sort.allCases) { Text($0.rawValue).tag($0) }
                }
            } label: {
                Label(selectedSort.shortLabel, systemImage: "arrow.up.arrow.down")
            }
            .accessibilityLabel("Sort tracks")

            if library.folders.count > 1 {
                Menu {
                    Picker("Folder", selection: $folder) {
                        Text("All folders").tag(UUID?.none)
                        ForEach(library.folders) { item in Text(item.displayName).tag(Optional(item.id)) }
                    }
                } label: {
                    Label(library.folders.first(where: { $0.id == folder })?.displayName ?? "Folder", systemImage: "folder")
                        .lineLimit(1)
                }
                .accessibilityLabel("Filter by folder")
            }
            Spacer(minLength: 0)
            if let openSampler {
                Button(action: openSampler) { Label("Sampler", systemImage: "waveform") }
                    .buttonStyle(.plain)
            }
        }
        .font(Faceplate.label(10, weight: .semibold))
        .lineLimit(1)
        .padding(.horizontal, 9)
        .frame(minHeight: 29)
        .background(Faceplate.plate)
    }

    @ViewBuilder
    private var results: some View {
        if loading || library.isScanning || library.isAnalyzing {
            Text(loading ? "Loading track…" : library.isScanning ? "Scanning folders…" : "Analyzing tracks…")
                .font(Faceplate.label(10))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Faceplate.headerGray)
        }

        let rows = visibleRows
        Group {
            if selectedSort == .manual && rows.count > 1 {
                List {
                    notices(isEmpty: false)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    ForEach(rows) { row in
                        trackRow(row)
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Faceplate.key)
                            .listRowSeparator(.hidden)
                            .moveDisabled(saving || loading)
                    }
                    .onMove { move(rows, from: $0, to: $1) }
                }
                .listStyle(.plain)
                .environment(\.defaultMinListRowHeight, 39)
                .environment(\.editMode, .constant(.active))
                .scrollContentBackground(.hidden)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        notices(isEmpty: rows.isEmpty)
                        ForEach(rows) { trackRow($0) }
                    }
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func notices(isEmpty: Bool) -> some View {
        ForEach(library.folders.filter { !$0.available }) { folder in
            Button { relink(folder.id) } label: {
                Label("Relink \(folder.displayName)", systemImage: "folder.badge.questionmark")
                    .font(Faceplate.label(11, weight: .semibold))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(9)
                    .background(Faceplate.key)
            }
            .buttonStyle(.plain)
        }
        if isEmpty && !library.isScanning {
            if library.folders.isEmpty {
                Button(action: emptyAction) {
                    Label(deckNumber == nil ? "Import tracks" : "Open Settings to import",
                          systemImage: deckNumber == nil ? "folder.badge.plus" : "gearshape")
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
    }

    @ViewBuilder
    private func trackRow(_ row: LibraryRow) -> some View {
        if let select {
            Button { select(row.id) } label: { rowContent(row) }
                .buttonStyle(.plain)
                .disabled(loading || !row.track.available || row.analysis?.failure != nil)
        } else if let assignSample, isSample(row), row.track.available {
            HStack(spacing: 4) {
                rowContent(row)
                Button("Assign to Pad") { assignSample(URL(fileURLWithPath: row.track.path)) }
                    .buttonStyle(SettingsKeyStyle())
            }
        } else {
            rowContent(row)
        }
    }

    private func rowContent(_ row: LibraryRow) -> some View {
        let unavailable = !row.track.available || row.analysis?.failure != nil
        return HStack(spacing: 8) {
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
