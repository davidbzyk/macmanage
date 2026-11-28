import SwiftUI
import Scanner
import Visualization

/// Radial sunburst of the current folder: one ring per level, one hue per top-level branch.
/// Hovering an arc shows it in the center; clicking a folder drills in, clicking the center drills up.
struct SunburstView: View {
    /// How long a drill in or out animates.
    public static let drillInDuration: Double = 0.32

    /// The scan being shown.
    let session: ScanSession
    /// Light or dark, which sets how rings shade with depth.
    @Environment(\.colorScheme) private var colorScheme
    /// The arcs from the last finished layout.
    @State private var arcs: [LaidArc] = []
    /// The arc under the pointer, if any.
    @State private var hovered: LaidArc.ID?
    /// The opened group, if any; it applies only while its folder is the current one.
    @State private var focus: GroupFocus?
    /// At-most-one-in-flight layout Task. A new recompute cancels the previous one, so a
    /// resize drag or rapid drill never piles up overlapping full-tree layout passes.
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
                ZStack {
                    Canvas { ctx, size in
                        drawArcs(in: ctx, size: size)
                    }
                    .background(Color(.windowBackgroundColor))
                    .gesture(
                        SpatialTapGesture(coordinateSpace: .local)
                            .onEnded { value in handleTap(at: value.location, in: geo.size) }
                    )
                    .onContinuousHover(coordinateSpace: .local) { phase in
                        switch phase {
                        case .active(let point): hovered = hit(at: point, in: geo.size)?.id
                        case .ended: hovered = nil
                        }
                    }

                    centerLabel(in: geo.size)
                }
                .accessibilityChildren {
                    ForEach(arcs) { arc in
                        let thickness = arc.outerRadius - arc.innerRadius
                        let pos = arcMidpoint(for: arc, in: geo.size)
                        Color.clear
                            .frame(width: max(thickness, 8), height: max(thickness, 8))
                            .position(x: pos.x, y: pos.y)
                            .accessibilityLabel(accessibilityLabel(for: arc))
                            .accessibilityAddTraits(.isButton)
                    }
                }
                .onAppear { recompute(in: geo.size) }
                .onDisappear { layoutTask?.cancel() }
                .onChange(of: geo.size) { _, newSize in recompute(in: newSize, debounce: true) }
                .onChange(of: session.currentRoot) { _, _ in recompute(in: geo.size) }
                .onChange(of: focus) { _, _ in recompute(in: geo.size) }
                .onChange(of: session.snapshot?.totalRecords ?? 0) { _, _ in recompute(in: geo.size) }
            }
        }
    }

    /// A group the user opened: its folder, and how many of that folder's largest children to leave out.
    private struct GroupFocus: Equatable {
        /// The folder the group belongs to.
        let root: NodeRef
        /// How many of the folder's largest children the opened view leaves out.
        let skip: Int
    }

    /// The live snapshot, or an empty one before the first scan.
    private var snapshot: TreeSnapshot { session.snapshot ?? EmptySnapshot.shared }

    /// How many of the current folder's largest children are hidden because a group is open.
    private var skip: Int { focus?.root == session.currentRoot ? focus?.skip ?? 0 : 0 }

    /// The current folder's name and size, or nil before a scan.
    private var currentRootInfo: (name: String, size: Int64)? {
        guard let snap = session.snapshot, session.currentRoot.isValid else { return nil }
        let record = snap.record(at: session.currentRoot)
        return (snap.name(record.nameRef), record.allocatedSize)
    }

    /// Radius of the center hole and of the outer edge for a canvas of `size`.
    private static func radii(for size: CGSize) -> (inner: CGFloat, outer: CGFloat) {
        let shortSide = min(size.width, size.height)
        return (shortSide * 0.2, shortSide * 0.47)
    }

    /// Compute the sunburst layout off the main thread into `arcs`. `debounce` (resize
    /// drag) waits ~150ms first; any newer recompute cancels the in-flight Task.
    private func recompute(in size: CGSize, debounce: Bool = false) {
        layoutTask?.cancel()
        guard let snap = session.snapshot, size.width > 0, size.height > 0 else {
            arcs = []
            return
        }
        let radii = Self.radii(for: size)
        let root = session.currentRoot
        let skip = skip
        layoutTask = Task {
            if debounce {
                try? await Task.sleep(nanoseconds: 150_000_000)
                if Task.isCancelled { return }
            }
            let computed = await Task.detached(priority: .userInitiated) {
                SunburstLayout.layout(of: root, in: snap, innerRadius: radii.inner, maxRadius: radii.outer,
                                      skippingLargest: skip)
            }.value
            if Task.isCancelled { return }
            arcs = computed
        }
    }

    // MARK: - Drawing

    /// Fills every arc, separates them with background-colored gaps, then outlines the selection
    /// and labels each arc that has room for its name.
    private func drawArcs(in ctx: GraphicsContext, size: CGSize) {
        guard !arcs.isEmpty else {
            let placeholder = Text("Drill into a folder").foregroundStyle(.secondary)
            ctx.draw(placeholder, at: CGPoint(x: size.width / 2, y: size.height / 2))
            return
        }
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let gap = Color(.windowBackgroundColor)
        for arc in arcs {
            let path = sectorPath(for: arc, center: center)
            ctx.fill(path, with: .color(fill(for: arc, hovered: arc.id == hovered)))
            ctx.stroke(path, with: .color(gap), lineWidth: 1)
        }
        if let selected = arcs.first(where: { !$0.isGroup && $0.nodeRef == session.selection }) {
            ctx.stroke(sectorPath(for: selected, center: center), with: .color(.accentColor), lineWidth: 2)
        }
        for arc in arcs where !arc.isGroup && !session.trashedRefs.contains(arc.nodeRef) {
            drawLabel(for: arc, in: ctx, center: center)
        }
    }

    /// The fill for `arc`: its branch hue, softer with each ring (lighter in light mode, deeper in
    /// dark mode). Groups of small items are a quiet gray; deleted items fade out.
    private func fill(for arc: LaidArc, hovered: Bool) -> Color {
        if arc.isGroup { return Color(.systemGray).opacity(hovered ? 0.55 : 0.3) }
        let ring = Double(arc.depth - 1)
        var saturation = max(0.2, 0.62 - 0.08 * ring)
        var brightness = colorScheme == .dark ? max(0.4, 0.8 - 0.08 * ring) : min(0.97, 0.84 + 0.035 * ring)
        if hovered {
            saturation = min(1, saturation + 0.12)
            brightness = min(1, brightness + 0.08)
        }
        let color = Color(hue: arc.hue, saturation: saturation, brightness: brightness)
        return session.trashedRefs.contains(arc.nodeRef) ? color.opacity(0.25) : color
    }

    /// Draws `arc`'s name along its tangent when it fits, turned so it never reads upside down.
    private func drawLabel(for arc: LaidArc, in ctx: GraphicsContext, center: CGPoint) {
        let radius = (arc.innerRadius + arc.outerRadius) / 2
        guard Double(radius) * arc.angularSpan >= 30 else { return }  // too short for any name; skip measuring
        let text = ctx.resolve(Text(arc.name).font(.system(size: 11, weight: .medium)).foregroundStyle(Color.primary.opacity(0.85)))
        let textSize = text.measure(in: CGSize(width: 1000, height: 100))
        guard SunburstLayout.labelFits(arc, width: textSize.width, height: textSize.height) else { return }
        let middle = (arc.startRadians + arc.endRadians) / 2
        let screenAngle = middle - .pi / 2  // 12 o'clock is 0 in the layout
        var labelCtx = ctx
        labelCtx.translateBy(x: center.x + radius * cos(screenAngle), y: center.y + radius * sin(screenAngle))
        labelCtx.rotate(by: .radians(sin(screenAngle) > 0 ? middle + .pi : middle))
        labelCtx.draw(text, at: .zero)
    }

    /// The closed outline of `arc` around `center`.
    private func sectorPath(for arc: LaidArc, center: CGPoint) -> Path {
        let start = arc.startRadians - .pi / 2  // 12 o'clock is 0 in the layout
        let end = arc.endRadians - .pi / 2
        var path = Path()
        path.addArc(center: center, radius: arc.outerRadius, startAngle: .radians(start), endAngle: .radians(end), clockwise: false)
        path.addArc(center: center, radius: arc.innerRadius, startAngle: .radians(end), endAngle: .radians(start), clockwise: true)
        path.closeSubpath()
        return path
    }

    // MARK: - Center

    /// The hovered arc's name, size and share of the current folder; otherwise the current folder,
    /// or its smaller items while a group is open. Clicking it drills up a level.
    @ViewBuilder
    private func centerLabel(in size: CGSize) -> some View {
        if let root = currentRootInfo {
            let arc = arcs.first { $0.id == hovered }
            let shown = skip > 0 ? arcs.filter { $0.depth == 1 }.reduce(Int64(0)) { $0 + $1.allocatedSize } : root.size
            VStack(spacing: 3) {
                Text(arc.map(title(for:)) ?? (skip > 0 ? "Smaller items in \(root.name)" : root.name))
                    .font(.headline)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                Text(ListRow.formatBytes(arc?.allocatedSize ?? shown))
                    .font(.title3.monospacedDigit())
                    .foregroundStyle(.secondary)
                if let arc, root.size > 0 {
                    let share = Double(arc.allocatedSize) / Double(root.size)
                    Text("\(share.formatted(.percent.precision(.fractionLength(1)))) of \(root.name)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: Self.radii(for: size).inner * 1.6)
            .contentShape(Circle())
            .onTapGesture(perform: drillUp)
        }
    }

    /// The name shown for `arc`: its own, or a count for a group of small items.
    private func title(for arc: LaidArc) -> String {
        arc.isGroup ? "\(arc.groupCount) smaller items" : arc.name
    }

    // MARK: - Interaction

    /// The arc under `point`, if any.
    private func hit(at point: CGPoint, in size: CGSize) -> LaidArc? {
        let dx = Double(point.x - size.width / 2)
        let dy = Double(point.y - size.height / 2)
        let radius = CGFloat((dx * dx + dy * dy).squareRoot())
        var theta = atan2(dy, dx) + .pi / 2  // 0 at 12 o'clock, as the layout measures it
        if theta < 0 { theta += 2 * .pi }
        return arcs.first { arc in
            radius >= arc.innerRadius && radius <= arc.outerRadius
                && theta >= arc.startRadians && theta < arc.endRadians
        }
    }

    /// Clicking the hole drills up; a folder selects and drills in; a file selects; a group opens its folder.
    private func handleTap(at point: CGPoint, in size: CGSize) {
        let dx = point.x - size.width / 2
        let dy = point.y - size.height / 2
        if (dx * dx + dy * dy).squareRoot() < Self.radii(for: size).inner {
            drillUp()
            return
        }
        guard let hit = hit(at: point, in: size) else { return }
        if hit.isGroup {
            open(hit)
            return
        }
        session.selection = hit.nodeRef
        if hit.isDirectory { drill(into: hit.nodeRef) }
    }

    /// Spreads `group`'s members over the full circle, drilling into its folder first when needed.
    /// The members are the folder's smallest children, so the view leaves out all the others.
    private func open(_ group: LaidArc) {
        guard let snap = session.snapshot else { return }
        focus = GroupFocus(root: group.nodeRef, skip: snap.children(of: group.nodeRef).count - group.groupCount)
        drill(into: group.nodeRef)
    }

    /// Makes `ref` the current folder, animated, unless it already is.
    private func drill(into ref: NodeRef) {
        guard ref != session.currentRoot else { return }
        withAnimation(.easeInOut(duration: Self.drillInDuration)) {
            session.currentRoot = ref
        }
    }

    /// Closes an open group, or else climbs to the current folder's parent, if it has one.
    private func drillUp() {
        if skip > 0 {
            focus = nil
            return
        }
        guard let snap = session.snapshot, session.currentRoot.isValid else { return }
        let parent = snap.record(at: session.currentRoot).parentRef
        guard parent.isValid else { return }
        drill(into: parent)
    }

    // MARK: - Accessibility

    /// Midpoint of `arc` on screen, where its accessibility element sits.
    private func arcMidpoint(for arc: LaidArc, in size: CGSize) -> CGPoint {
        let midRadius = (arc.innerRadius + arc.outerRadius) / 2
        let midAngle = (arc.startRadians + arc.endRadians) / 2 - .pi / 2
        return CGPoint(
            x: size.width / 2 + midRadius * CGFloat(cos(midAngle)),
            y: size.height / 2 + midRadius * CGFloat(sin(midAngle))
        )
    }

    /// What VoiceOver reads for `arc`.
    private func accessibilityLabel(for arc: LaidArc) -> String {
        let kind = arc.isGroup ? "group" : arc.isDirectory ? "folder" : "file"
        return "\(title(for: arc)), \(kind), \(ListRow.formatBytes(arc.allocatedSize))"
    }
}
