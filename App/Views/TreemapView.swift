import SwiftUI
import Scanner
import Visualization

/// Squarified treemap view backed by SwiftUI Canvas. The pure layout work happens in
/// `Visualization.SquarifiedTreemap.layout(...)`; this view handles rendering, hit testing,
/// drill-in animation, and accessibility.
///
/// Animation duration is a static constant so tests can assert against it (`drillInDuration`).
struct TreemapView: View {
    /// Wall-clock duration of the drill-in animation, in seconds. Asserting against a
    /// constant beats trying to measure wall-clock timing in CI.
    public static let drillInDuration: Double = 0.28

    let session: ScanSession
    @State private var cells: [LaidCell] = []
    @State private var lastBounds: CGRect = .zero
    @State private var hoveredCell: NodeRef?
    /// At-most-one-in-flight layout Task. A new recompute cancels the previous one, so a
    /// resize drag or a rapid drill never piles up overlapping full-tree layout passes.
    @State private var layoutTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 0) {
            BreadcrumbView(snapshot: snapshot, currentRoot: Binding(
                get: { session.currentRoot },
                set: { newValue in
                    withAnimation(.easeInOut(duration: Self.drillInDuration)) {
                        session.currentRoot = newValue
                    }
                }
            ))
            .padding(.horizontal)
            .padding(.vertical, 6)
            .background(.thinMaterial)
            Divider()

            GeometryReader { geo in
                Canvas { ctx, size in
                    drawCells(in: ctx, size: size)
                } symbols: {
                    // No symbols: labels are resolved and drawn directly in `drawCells`.
                }
                .background(Color(.windowBackgroundColor))
                .onAppear { recomputeLayout(in: geo.size) }
                .onDisappear { layoutTask?.cancel() }
                .onChange(of: geo.size) { _, newSize in recomputeLayout(in: newSize, debounce: true) }
                .onChange(of: session.currentRoot) { _, _ in recomputeLayout(in: geo.size) }
                .onChange(of: session.snapshot?.totalRecords ?? 0) { _, _ in recomputeLayout(in: geo.size) }
                .gesture(
                    SpatialTapGesture(coordinateSpace: .local)
                        .onEnded { value in handleTap(at: value.location) }
                )
                .accessibilityChildren {
                    ForEach(cells) { cell in
                        Color.clear
                            .frame(width: cell.rect.width, height: cell.rect.height)
                            .position(x: cell.rect.midX, y: cell.rect.midY)
                            .accessibilityLabel(accessibilityLabel(for: cell))
                            .accessibilityAddTraits(.isButton)
                    }
                }
            }
        }
    }

    private var snapshot: TreeSnapshot { session.snapshot ?? EmptySnapshot.shared }

    /// Compute the squarified layout off the main thread into `cells`. `debounce` (resize
    /// drag) waits ~150ms first; any newer recompute cancels the in-flight Task so only the
    /// final geometry runs the full layout. The previously laid `cells` stay drawn meanwhile.
    private func recomputeLayout(in size: CGSize, debounce: Bool = false) {
        let bounds = CGRect(origin: .zero, size: size)
        layoutTask?.cancel()
        guard let snap = session.snapshot, bounds.width > 0, bounds.height > 0 else {
            cells = []
            lastBounds = bounds
            return
        }
        let root = session.currentRoot
        layoutTask = Task {
            if debounce {
                try? await Task.sleep(nanoseconds: 150_000_000)
                if Task.isCancelled { return }
            }
            let computed = await Task.detached(priority: .userInitiated) {
                SquarifiedTreemap.layout(of: root, in: snap, bounds: bounds)
            }.value
            if Task.isCancelled { return }
            cells = computed
            lastBounds = bounds
        }
    }

    private func handleTap(at point: CGPoint) {
        // Linear scan over the laid-out cells; sub-pixel cells are already culled by the layout.
        guard let hit = cells.first(where: { $0.rect.contains(point) }) else { return }
        session.selection = hit.nodeRef
        if hit.isDirectory {
            withAnimation(.easeInOut(duration: Self.drillInDuration)) {
                session.currentRoot = hit.nodeRef
            }
        }
    }

    private func drawCells(in ctx: GraphicsContext, size: CGSize) {
        guard !cells.isEmpty else {
            ctx.draw(Text("Pick a folder to scan").foregroundStyle(.secondary), at: CGPoint(x: size.width / 2, y: size.height / 2))
            return
        }
        for cell in cells {
            let color = color(for: cell)
            var path = Path()
            path.addRect(cell.rect)
            ctx.fill(path, with: .color(color))
            ctx.stroke(path, with: .color(Color(.separatorColor).opacity(0.6)), lineWidth: 0.5)

            // Label only if the cell is large enough to fit a single-line caption.
            if cell.rect.width > 60, cell.rect.height > 18 {
                let label = Text(cell.name)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.92))
                let resolved = ctx.resolve(label)
                let labelSize = resolved.measure(in: cell.rect.size)
                if labelSize.width < cell.rect.width - 8 {
                    ctx.draw(resolved, at: CGPoint(x: cell.rect.midX, y: cell.rect.midY), anchor: .center)
                }
            }

            // Trashed overlay
            if session.trashedRefs.contains(cell.nodeRef) {
                ctx.fill(path, with: .color(.red.opacity(0.25)))
            }
        }
    }

    private func color(for cell: LaidCell) -> Color {
        // Hue-driven; saturation/brightness scaled by depth so deeper nodes are subtler.
        DepthDimming.color(
            hue: cell.categoryHue,
            depth: cell.depth,
            isDirectory: cell.isDirectory,
            depthFactor: 0.04,
            cap: 0.3,
            directorySaturation: 0.18,
            directoryBrightness: 0.55,
            fileSaturation: 0.55,
            fileBrightness: 0.78
        )
    }

    private func accessibilityLabel(for cell: LaidCell) -> String {
        let sizeText = ListRow.formatBytes(cell.allocatedSize)
        let kind = cell.isDirectory ? "folder" : "file"
        return "\(cell.name), \(kind), \(sizeText)"
    }
}
