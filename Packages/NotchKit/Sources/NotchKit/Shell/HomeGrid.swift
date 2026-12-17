import SwiftUI
import QoLCore

/// Tiles in the user's order. In edit mode they can be dragged around, hidden and brought back.
struct HomeGrid: View {
    @ObservedObject var display: NotchDisplay
    @ObservedObject var feature: NotchFeature
    @State private var dragged: String?
    @State private var offset = CGSize.zero
    @State private var grabbed = CGPoint.zero

    var body: some View {
        let tiles = display.visibleTiles, all = display.tiles
        VStack(spacing: 10) {
            if tiles.isEmpty {
                EmptyHint(icon: "square.grid.2x2", title: all.isEmpty ? "No widgets yet" : "All widgets are hidden",
                          detail: all.isEmpty ? "Turn on features with a notch widget in Settings." : "Use the edit button to bring them back.")
                    .frame(height: NotchLayout.cell.height)
            } else {
                GeometryReader { g in grid(tiles, all.map(\.id), g.size.width) }
            }
            if display.editing { tray(all) }
        }
    }

    private func grid(_ tiles: [NotchWidget], _ available: [String], _ width: CGFloat) -> some View {
        let frames = GridPacker.frames(units: tiles.map(NotchDisplay.units), columns: display.layout.size.columns, width: width,
                                       height: NotchLayout.cell.height, gap: NotchLayout.gap)
        let height = frames.map(\.maxY).max() ?? 0
        return ScrollView(.vertical) {
            ZStack(alignment: .topLeading) {
                ForEach(Array(tiles.enumerated()), id: \.element.id) { i, w in
                    let f = frames[i], lifted = dragged == w.id
                    tile(w)
                        .frame(width: f.width, height: f.height)
                        .scaleEffect(lifted ? 1.04 : 1).shadow(color: .black.opacity(lifted ? 0.6 : 0), radius: 12)
                        .offset(x: lifted ? grabbed.x + offset.width : f.minX, y: lifted ? grabbed.y + offset.height : f.minY)
                        .zIndex(lifted ? 1 : 0)
                        .gesture(reorder(w.id, i, frames, tiles.map(\.id), available), isEnabled: display.editing)
                        .accessibilityActions {
                            if display.editing {
                                Button("Move left") { feature.home.shift(w.id, by: -1, among: available) }
                                Button("Move right") { feature.home.shift(w.id, by: 1, among: available) }
                                Button("Hide") { feature.home.hidden.insert(w.id) }
                            }
                        }
                }
            }
            .frame(width: width, height: height, alignment: .topLeading)
            .animation(Motion.content, value: tiles.map(\.id))
        }
        .scrollIndicators(.never).scrollBounceBehavior(.basedOnSize)
    }

    private func tile(_ w: NotchWidget) -> some View {
        w.view()
            .allowsHitTesting(!display.editing).opacity(display.editing ? 0.55 : 1)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(12)
            .notchCard(16)
            .clipShape(.rect(cornerRadius: 16, style: .continuous))
            .overlay { if display.editing { RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.white.opacity(0.28), style: StrokeStyle(lineWidth: 1, dash: [4, 3])) } }
            .overlay(alignment: .topTrailing) {
                if display.editing {
                    Button { withAnimation(Motion.content) { _ = feature.home.hidden.insert(w.id) } } label: {
                        Image(systemName: "minus").font(.system(size: 10, weight: .black)).foregroundStyle(.black).frame(width: 18, height: 18).background(.white, in: .circle)
                    }.buttonStyle(PressStyle()).padding(6).accessibilityLabel("Hide \(w.title)")
                }
            }
            .contentShape(.rect)
    }

    private func reorder(_ id: String, _ i: Int, _ frames: [CGRect], _ ids: [String], _ available: [String]) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .onChanged { v in
                if dragged != id { dragged = id; grabbed = frames[i].origin }
                offset = v.translation
                let c = CGPoint(x: grabbed.x + offset.width + frames[i].width / 2, y: grabbed.y + offset.height + frames[i].height / 2)
                guard let j = frames.firstIndex(where: { $0.insetBy(dx: $0.width * 0.2, dy: 10).contains(c) }), ids[j] != id, let now = ids.firstIndex(of: id) else { return }
                feature.home.move(id, before: j > now ? (j + 1 < ids.count ? ids[j + 1] : nil) : ids[j], among: available)
            }
            .onEnded { _ in withAnimation(Motion.content) { dragged = nil; offset = .zero } }
    }

    private func tray(_ all: [NotchWidget]) -> some View {
        let hidden = all.filter { feature.home.hidden.contains($0.id) }
        return ScrollView(.horizontal) {
            HStack(spacing: 6) {
                if hidden.isEmpty { Text("Drag to rearrange. Hidden widgets appear here.").notchCaption() }
                ForEach(hidden) { w in
                    Button { withAnimation(Motion.content) { _ = feature.home.hidden.remove(w.id) } } label: { Label(w.title, systemImage: "plus") }
                        .buttonStyle(PillButtonStyle()).accessibilityLabel("Show \(w.title)")
                }
            }.frame(minHeight: 36)
        }.scrollIndicators(.never).frame(height: 36)
    }
}
