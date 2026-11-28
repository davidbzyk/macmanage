import Foundation
import Scanner

extension TreeSnapshot {
    /// Depth-first walk shared by the finders, from `root` (default: scan root). Skips aggregates,
    /// which have no path. Packages below `root` are visited whole, as deleting inside breaks them.
    func walkNodes(from root: NodeRef? = nil, visiting visit: (NodeRef) -> Void) {
        let start = root ?? rootRef
        guard start.isValid else { return }
        var stack: [NodeRef] = [start]
        while let next = stack.popLast() {
            let flags = record(at: next).flags
            if NodeFlags.has(NodeFlags.isAggregate, in: flags) { continue }
            visit(next)
            if next != start && NodeFlags.has(NodeFlags.isPackage, in: flags) { continue }
            for child in children(of: next) {
                stack.append(child)
            }
        }
    }
}
