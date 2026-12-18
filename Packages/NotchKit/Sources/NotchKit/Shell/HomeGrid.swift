import SwiftUI
import QoLCore

/// Tiles in the user's order for this display. In edit mode they can be dragged around, hidden, brought back
/// and stacked into folders. An open folder shows its members instead.
struct HomeGrid: View {
    static let folderHeader: CGFloat = 30
    @ObservedObject var display: NotchDisplay
    @ObservedObject var feature: NotchFeature
    @State private var dragged: String?
    @State private var offset = CGSize.zero
    @State private var grabbed = CGPoint.zero
    /// False for the first frame, so the tiles can arrive one after another when the notch opens.
    @State private var appeared = false

    var body: some View {
        let tiles = display.visibleTiles, all = display.homeEntries, folder = display.folderMembers != nil
        VStack(spacing: 10) {
            if folder { folderHeader }
            if tiles.isEmpty {
                EmptyHint(icon: "square.grid.2x2", title: all.isEmpty ? "No widgets yet" : "All widgets are hidden",
                          detail: all.isEmpty ? "Turn on features with a notch widget in Settings." : "Use the edit button to bring them back.")
                    .frame(height: NotchLayout.cell.height)
            } else {
                GeometryReader { g in grid(tiles, all, folder, g.size.width) }
            }
            if display.editing && !folder { tray(all).transition(.move(edge: .bottom).combined(with: .opacity)) }
        }
        .onAppear { appeared = true }
    }

    private var folderHeader: some View {
        let f = display.openFolder.flatMap { feature.folders.folder($0) }
        return HStack(spacing: 6) {
            Button { withAnimation(Motion.content) { display.openFolder = nil } } label: {
                Label("Home", systemImage: "chevron.left").font(.system(size: 11.5, weight: .semibold))
            }.buttonStyle(PillButtonStyle()).accessibilityLabel("Close folder")
            Text(f?.title ?? "").font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
            Spacer()
            if display.editing, let f {
                Button("Unstack") { withAnimation(Motion.content) { display.openFolder = nil; feature.dissolve(f.id) } }.buttonStyle(PillButtonStyle(tint: Ink.yellow))
            }
        }.frame(height: Self.folderHeader - 10)
    }

    private func grid(_ tiles: [NotchWidget], _ all: [NotchWidget], _ inFolder: Bool, _ width: CGFloat) -> some View {
        let available = all.map(\.id)
        let frames = GridPacker.frames(units: tiles.map(NotchDisplay.units), columns: display.layout.size.columns, width: width,
                                       height: NotchLayout.cell.height, gap: NotchLayout.gap)
        let height = frames.map(\.maxY).max() ?? 0
        return ScrollView(.vertical) {
            ZStack(alignment: .topLeading) {
                ForEach(Array(tiles.enumerated()), id: \.element.id) { i, w in
                    let f = frames[i], lifted = dragged == w.id
                    tile(w, inFolder: inFolder, others: all.filter { $0.id != w.id })
                        .hoverLift(display.editing || lifted ? 1 : 1.02)
                        .opacity(appeared ? 1 : 0)
                        .scaleEffect(appeared || Motion.reduced ? 1 : 0.9, anchor: .top)
                        .offset(y: appeared || Motion.reduced ? 0 : -6)
                        .animation(Motion.reduced ? .easeOut(duration: 0.12) : Motion.content.delay(0.04 + Motion.stagger(i)), value: appeared)
                        .frame(width: f.width, height: f.height)
                        .scaleEffect(lifted ? 1.04 : 1).shadow(color: .black.opacity(lifted ? 0.6 : 0), radius: 12)
                        .offset(x: lifted ? grabbed.x + offset.width : f.minX, y: lifted ? grabbed.y + offset.height : f.minY)
                        .zIndex(lifted ? 1 : 0)
                        .transition(.scale(scale: 0.85).combined(with: .opacity))
                        .gesture(reorder(w.id, i, frames, tiles.map(\.id), available), isEnabled: display.editing && !inFolder)
                        .accessibilityActions {
                            if display.editing && !inFolder {
                                Button("Move left") { display.editHome { $0.shift(w.id, by: -1, among: available) } }
                                Button("Move right") { display.editHome { $0.shift(w.id, by: 1, among: available) } }
                                Button("Hide") { display.editHome { _ = $0.hidden.insert(w.id) } }
                            }
                        }
                }
            }
            .frame(width: width, height: height, alignment: .topLeading)
            // Tiles are separate glass that melts together only while one is dragged over another.
            .glassGroup(spacing: NotchLayout.gap / 2)
            .animation(Motion.content, value: tiles.map(\.id))
        }
        .scrollIndicators(.never).scrollBounceBehavior(.basedOnSize)
    }

    private func tile(_ w: NotchWidget, inFolder: Bool, others: [NotchWidget]) -> some View {
        let isFolder = Folders.isFolder(w.id)
        return w.view()
            .allowsHitTesting(!display.editing).opacity(display.editing ? 0.55 : 1)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(12)
            .clipShape(.rect(cornerRadius: 16, style: .continuous))
            .notchCard(16)
            .overlay { if display.editing { RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.white.opacity(0.28), style: StrokeStyle(lineWidth: 1, dash: [4, 3])).transition(.opacity) } }
            .overlay(alignment: .topTrailing) {
                if display.editing {
                    Button {
                        withAnimation(Motion.content) { if inFolder { feature.unstack(w.id) } else { display.editHome { _ = $0.hidden.insert(w.id) } } }
                    } label: {
                        Image(systemName: inFolder ? "arrow.up.forward" : "minus").font(.system(size: 10, weight: .black)).foregroundStyle(.black).frame(width: 18, height: 18).notchGlass(Circle(), tint: .white.opacity(0.9), interactive: true)
                    }.buttonStyle(PressStyle()).padding(6).transition(.scale(scale: 0.5).combined(with: .opacity))
                        .accessibilityLabel(inFolder ? "Take \(w.title) out of the folder" : "Hide \(w.title)")
                }
            }
            .contentShape(.rect)
            .contextMenu {
                if display.editing && !inFolder {
                    if isFolder {
                        Button("Open Folder") { withAnimation(Motion.content) { display.openFolder = w.id } }
                        Button("Unstack Folder") { withAnimation(Motion.content) { feature.dissolve(w.id) } }
                    } else if !others.isEmpty {
                        Menu("Stack With") { ForEach(others) { o in Button(o.title) { withAnimation(Motion.content) { feature.stack(w.id, onto: o.id) } } } }
                    }
                }
            }
    }

    private func reorder(_ id: String, _ i: Int, _ frames: [CGRect], _ ids: [String], _ available: [String]) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .onChanged { v in
                if dragged != id { dragged = id; grabbed = frames[i].origin }
                offset = v.translation
                let c = CGPoint(x: grabbed.x + offset.width + frames[i].width / 2, y: grabbed.y + offset.height + frames[i].height / 2)
                guard let j = frames.firstIndex(where: { $0.insetBy(dx: $0.width * 0.2, dy: 10).contains(c) }), ids[j] != id, let now = ids.firstIndex(of: id) else { return }
                display.editHome { $0.move(id, before: j > now ? (j + 1 < ids.count ? ids[j + 1] : nil) : ids[j], among: available) }
            }
            .onEnded { _ in withAnimation(Motion.content) { dragged = nil; offset = .zero } }
    }

    private func tray(_ all: [NotchWidget]) -> some View {
        let hidden = all.filter { display.home.hidden.contains($0.id) }
        return ScrollView(.horizontal) {
            HStack(spacing: 6) {
                if hidden.isEmpty { Text("Drag to rearrange, right-click to stack. Hidden widgets appear here.").notchCaption() }
                ForEach(hidden) { w in
                    Button { withAnimation(Motion.content) { display.editHome { _ = $0.hidden.remove(w.id) } } } label: { Label(w.title, systemImage: "plus") }
                        .buttonStyle(PillButtonStyle()).accessibilityLabel("Show \(w.title)")
                        .transition(.scale(scale: 0.8).combined(with: .opacity))
                }
            }.frame(minHeight: 36).animation(Motion.content, value: hidden.map(\.id))
        }.scrollIndicators(.never).frame(height: 36)
    }
}

/// A folder on Home or in Quick Launch: up to four member glyphs, opens on click.
struct FolderTile: View {
    let title: String
    let icons: [String]
    let open: () -> Void
    var body: some View {
        Button(action: open) {
            VStack(spacing: 8) {
                LazyVGrid(columns: [GridItem(.fixed(26), spacing: 6), GridItem(.fixed(26), spacing: 6)], spacing: 6) {
                    ForEach(Array(icons.prefix(4).enumerated()), id: \.offset) { _, i in
                        Image(systemName: i).font(.system(size: 12, weight: .semibold)).frame(width: 26, height: 26).notchCard(7)
                    }
                }.frame(width: 58)
                Text(title).font(.system(size: 11.5, weight: .semibold)).lineLimit(1)
                Text(icons.count == 1 ? "1 widget" : "\(icons.count) widgets").notchCaption()
            }.frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(.rect)
        }.buttonStyle(PressStyle()).accessibilityLabel("Folder \(title), \(icons.count) widgets").accessibilityHint("Opens the folder")
    }
}
