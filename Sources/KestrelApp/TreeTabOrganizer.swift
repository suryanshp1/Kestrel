import Foundation

/// Pure, cycle-safe vertical tree-tab layout & subtree traversal over `[BrowserTabModel]`.
enum TreeTabOrganizer {
    nonisolated static let maxVisualDepth: Int = 3

    struct VisibleRow: Sendable {
        let tab: BrowserTabModel
        let depth: Int
        let hasChildren: Bool
        let isCollapsed: Bool
        let hiddenDescendantCount: Int
    }

    /// Returns tabs in visual tree order with collapsed subtrees omitted and depth capped at `maxVisualDepth`.
    nonisolated static func visibleRows(
        from tabs: [BrowserTabModel],
        collapsedIDs: Set<UUID>
    ) -> [VisibleRow] {
        guard !tabs.isEmpty else { return [] }
        let byID = Dictionary(tabs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var childrenByParent: [UUID: [BrowserTabModel]] = [:]
        var roots: [BrowserTabModel] = []

        for tab in tabs {
            if let pid = tab.parentTabID, pid != tab.id, byID[pid] != nil {
                childrenByParent[pid, default: []].append(tab)
            } else {
                roots.append(tab)
            }
        }

        func countDescendants(of rootID: UUID, seen: inout Set<UUID>) -> Int {
            var count = 0
            for child in childrenByParent[rootID] ?? [] {
                guard seen.insert(child.id).inserted else { continue }
                count += 1 + countDescendants(of: child.id, seen: &seen)
            }
            return count
        }

        var rows: [VisibleRow] = []
        var visited: Set<UUID> = []
        var suppressed: Set<UUID> = []

        func markSuppressed(_ rootID: UUID) {
            for child in childrenByParent[rootID] ?? [] {
                guard suppressed.insert(child.id).inserted else { continue }
                markSuppressed(child.id)
            }
        }

        func walk(_ tab: BrowserTabModel, rawDepth: Int) {
            guard visited.insert(tab.id).inserted else { return }
            let directChildren = (childrenByParent[tab.id] ?? []).filter { !visited.contains($0.id) }
            let hasChildren = !directChildren.isEmpty
            let isCollapsed = hasChildren && collapsedIDs.contains(tab.id)
            let hiddenCount: Int
            if isCollapsed {
                var subSeen: Set<UUID> = [tab.id]
                hiddenCount = countDescendants(of: tab.id, seen: &subSeen)
                markSuppressed(tab.id)
            } else {
                hiddenCount = 0
            }
            rows.append(VisibleRow(
                tab: tab,
                depth: min(rawDepth, maxVisualDepth),
                hasChildren: hasChildren,
                isCollapsed: isCollapsed,
                hiddenDescendantCount: hiddenCount
            ))
            if !isCollapsed {
                for child in directChildren {
                    walk(child, rawDepth: rawDepth + 1)
                }
            }
        }

        for root in roots {
            walk(root, rawDepth: 0)
        }
        // Append any tabs unreachable from roots (e.g., pure parentTabID cycles), excluding collapsed subtrees.
        for tab in tabs where !visited.contains(tab.id) && !suppressed.contains(tab.id) {
            walk(tab, rawDepth: 0)
        }
        return rows
    }

    /// Returns all descendant tab IDs of `rootID` in BFS order, guarding against cycles.
    nonisolated static func descendantIDs(of rootID: UUID, in tabs: [BrowserTabModel]) -> [UUID] {
        var childrenByParent: [UUID: [UUID]] = [:]
        for tab in tabs {
            if let pid = tab.parentTabID, pid != tab.id {
                childrenByParent[pid, default: []].append(tab.id)
            }
        }
        var result: [UUID] = []
        var visited: Set<UUID> = [rootID]
        var queue: [UUID] = childrenByParent[rootID] ?? []
        var idx = 0
        while idx < queue.count {
            let current = queue[idx]
            idx += 1
            guard visited.insert(current).inserted else { continue }
            result.append(current)
            if let kids = childrenByParent[current] {
                queue.append(contentsOf: kids)
            }
        }
        return result
    }
}
