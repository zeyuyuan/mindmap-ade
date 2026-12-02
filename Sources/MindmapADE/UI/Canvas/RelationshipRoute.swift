import AppKit
import MindMapCore

extension CGPoint {
    fileprivate func offset(_ dx: CGFloat, _ dy: CGFloat) -> CGPoint { CGPoint(x: x + dx, y: y + dy) }
    fileprivate func unitDirection(to other: CGPoint) -> CGVector {
        let dx = other.x - x
        let dy = other.y - y
        let length = max(0.001, hypot(dx, dy))
        return CGVector(dx: dx / length, dy: dy / length)
    }
    fileprivate func halfway(to other: CGPoint) -> CGPoint { offset((other.x - x) / 2, (other.y - y) / 2) }
}

extension CGRect {
    fileprivate var centerPoint: CGPoint { CGPoint(x: midX, y: midY) }
}

struct RelationshipRoute {
    let path: CGPath
    let head: CGPath
    let baseline: CGPoint
    let handle: CGPoint
    let labelFrame: CGRect
    let bounds: CGRect
    /// Includes rejected alternatives so removing an obstacle can restore a shorter route.
    private(set) var obstacleBounds = CGRect.null
    private let samples: [CGPoint]
    private let length: CGFloat

    private enum Side {
        case right, left, top, bottom

        func port(on rect: CGRect, toward point: CGPoint) -> CGPoint {
            guard !rect.isEmpty else { return rect.origin }
            let dx = point.x - rect.midX
            let dy = point.y - rect.midY
            // Keep the attachment on the flat section of the rounded card.
            let safeX = max(0, rect.width / 2 - 8)
            let safeY = max(0, rect.height / 2 - 8)
            switch self {
            case .left, .right:
                let y = dy * rect.width / (2 * max(1, abs(dx)))
                return CGPoint(
                    x: self == .left ? rect.minX - 2 : rect.maxX + 2, y: rect.midY + min(safeY, max(-safeY, y)))
            case .top, .bottom:
                let x = dx * rect.height / (2 * max(1, abs(dy)))
                return CGPoint(
                    x: rect.midX + min(safeX, max(-safeX, x)), y: self == .top ? rect.minY - 2 : rect.maxY + 2)
            }
        }

        func control(from port: CGPoint, toward handle: CGPoint, distance: CGFloat) -> CGPoint {
            let reach: CGFloat
            switch self {
            case .left, .right: reach = abs(handle.x - port.x)
            case .top, .bottom: reach = abs(handle.y - port.y)
            }
            let distance = min(distance, max(2, reach * 0.85))

            return switch self {
            case .right: port.offset(distance, 0)
            case .left: port.offset(-distance, 0)
            case .top: port.offset(0, -distance)
            case .bottom: port.offset(0, distance)
            }
        }

        func alternate(toward point: CGPoint, from rect: CGRect) -> Self {
            switch self {
            case .right, .left: return point.y < rect.midY ? .top : .bottom
            case .top, .bottom: return point.x < rect.midX ? .left : .right
            }
        }

        static func facing(_ other: CGPoint, from rect: CGRect) -> Self {
            let dx = other.x - rect.midX
            let dy = other.y - rect.midY
            if abs(dx) * max(1, rect.height) > abs(dy) * max(1, rect.width) { return dx < 0 ? .left : .right }
            return dy < 0 ? .top : .bottom
        }
    }

    private struct Endpoints {
        let source: CGRect
        let target: CGRect
        let baseline: CGPoint
        let preferred: CGPoint
        let horizontal: Bool
        let normal: CGVector

        init(_ source: CGRect, _ target: CGRect, parentChild: Bool = false) {
            self.source = source
            self.target = target
            let a = Side.facing(target.centerPoint, from: source).port(on: source, toward: target.centerPoint)
            let b = Side.facing(source.centerPoint, from: target).port(on: target, toward: source.centerPoint)
            baseline = a.halfway(to: b)
            let dx = b.x - a.x
            let dy = b.y - a.y
            let distance = max(1, hypot(dx, dy))
            horizontal = abs(source.midX - target.midX) > abs(source.midY - target.midY)
            // A tree edge already occupies the centerline between a parent and child.
            let bow = parentChild ? 14 : min(10, max(0, distance - 24) * 0.05)
            let sign: CGFloat = (horizontal ? dx > 0 : dy > 0) ? -1 : 1
            normal = CGVector(dx: -dy / distance * sign, dy: dx / distance * sign)
            preferred = baseline.offset(normal.dx * bow, normal.dy * bow)
        }

        func route(
            through handle: CGPoint, labelWidth: CGFloat, alternateSource: Bool = false,
            alternateTarget: Bool = false, natural: Bool = false
        ) -> RelationshipRoute {
            // Once the handle passes both cards, leave and approach on that outside edge.
            // The same attachment rule runs for automatic routes and for the first frame of a drag.
            let extent = source.union(target)
            let outside: Side?
            if handle.x > extent.maxX {
                outside = .right
            } else if handle.x < extent.minX {
                outside = .left
            } else if handle.y < extent.minY {
                outside = .top
            } else if handle.y > extent.maxY {
                outside = .bottom
            } else {
                outside = nil
            }
            var first = outside ?? Side.facing(handle, from: source)
            var last = outside ?? Side.facing(handle, from: target)
            if alternateSource { first = first.alternate(toward: handle, from: source) }
            if alternateTarget { last = last.alternate(toward: handle, from: target) }
            let a = first.port(on: source, toward: handle)
            let b = last.port(on: target, toward: handle)
            let arm = min(100, hypot(b.x - a.x, b.y - a.y) * 0.45)
            let p = first.control(from: a, toward: handle, distance: arm)
            let outgoing = b.unitDirection(to: handle)
            let q =
                target.isEmpty
                ? b.offset(outgoing.dx * arm, outgoing.dy * arm)
                : last.control(from: b, toward: handle, distance: arm)

            // Split a natural cubic at t=1/2 (de Casteljau). Moving the join and its two
            // neighboring controls together preserves a smooth tangent and both card attachments.
            let begin = a.halfway(to: p)
            let between = p.halfway(to: q)
            let end = q.halfway(to: b)
            let incoming = begin.halfway(to: between)
            let leaving = between.halfway(to: end)
            let midpoint = incoming.halfway(to: leaving)
            let join = natural ? midpoint : handle
            let dx = join.x - midpoint.x
            let dy = join.y - midpoint.y
            let firstLeg = Cubic(start: a, first: begin, last: incoming.offset(dx, dy), end: join)
            let lastLeg = Cubic(start: join, first: leaving.offset(dx, dy), last: end, end: b)
            return RelationshipRoute(first: firstLeg, last: lastLeg, baseline: baseline, labelWidth: labelWidth)
        }
    }

    static func preview(from source: CGRect, to pointer: CGPoint) -> Self {
        let endpoints = Endpoints(source, CGRect(origin: pointer, size: .zero))
        return endpoints.route(through: endpoints.preferred, labelWidth: 0, natural: true)
    }

    static func make(
        arrow: TopicRelationship, from source: CGRect, to target: CGRect, layout: MapLayout,
        drag: MapDragPreview? = nil, obstacles: RelationshipObstacleIndex? = nil
    ) -> Self {
        let parentChild =
            arrow.bend == nil
            && (layout.nodes[arrow.source]?.children.contains(arrow.target) == true
                || layout.nodes[arrow.target]?.children.contains(arrow.source) == true)
        let ends = Endpoints(source, target, parentChild: parentChild)
        let width =
            arrow.label.isEmpty
            ? 0
            : min(
                CanvasStyle.relationshipLabelMaxWidth,
                ceil((arrow.label as NSString).size(withAttributes: [.font: CanvasStyle.relationshipLabelFont]).width))
        typealias Candidate = (route: Self, hits: Int, blocked: CGRect)
        var inspected = source.union(target)
        func finish(_ candidate: Candidate) -> Self {
            var route = candidate.route
            route.obstacleBounds = inspected
            return route
        }
        func better(_ a: Candidate, than b: Candidate) -> Bool {
            a.hits < b.hits || (a.hits == b.hits && a.route.length < b.route.length)
        }
        func candidate(at point: CGPoint, natural: Bool = false) -> Candidate {
            func score(_ route: Self) -> Candidate {
                inspected = inspected.union(route.obstacleQuery)
                let hits = route.obstacles(
                    arrow, layout: layout, drag: drag, source: source, target: target, index: obstacles)
                return (route, hits.count, hits.bounds)
            }
            var best = score(ends.route(through: point, labelWidth: width, natural: natural))
            guard best.hits > 0 else { return best }
            // A diagonal may be clear on the side of the destination even when its near corner is obstructed.
            for (first, last) in [(false, true), (true, false), (true, true)] {
                let next = score(
                    ends.route(
                        through: point, labelWidth: width, alternateSource: first, alternateTarget: last,
                        natural: natural))
                if better(next, than: best) { best = next }
            }
            return best
        }
        if let bend = arrow.bend {
            return finish(candidate(at: ends.baseline.offset(bend.width, bend.height)))
        }
        var best = candidate(at: ends.preferred, natural: true)
        guard best.hits > 0 else { return finish(best) }
        let extent = source.union(target).union(best.blocked)
        // Try nearby corridors before sending the arrow around the outside of the cards.
        let sameColumn = source.minX < target.maxX && target.minX < source.maxX
        let sameRow = source.minY < target.maxY && target.minY < source.maxY
        if !sameColumn && !sameRow {
            for shift: CGFloat in [16, 36] {
                for distance in [shift, -shift] {
                    let route = candidate(
                        at: ends.baseline.offset(ends.normal.dx * distance, ends.normal.dy * distance))
                    if better(route, than: best) { best = route }
                }
                if best.hits == 0 { return finish(best) }
            }
        }
        let outward: Side =
            layout.nodes[arrow.source]?.side == .left && layout.nodes[arrow.target]?.side == .left ? .left : .right
        let sides: [Side] =
            ends.horizontal ? [.top, .bottom] : (outward == .left ? [.left, .right] : [.right, .left])
        for side in sides {
            var envelope = extent
            for clearance: CGFloat in [16, 36, 64] {
                let handle: CGPoint
                switch side {
                case .right: handle = CGPoint(x: envelope.maxX + clearance, y: ends.baseline.y)
                case .left: handle = CGPoint(x: envelope.minX - clearance, y: ends.baseline.y)
                case .top: handle = CGPoint(x: ends.baseline.x, y: envelope.minY - clearance)
                case .bottom: handle = CGPoint(x: ends.baseline.x, y: envelope.maxY + clearance)
                }
                let route = candidate(at: handle)
                if better(route, than: best) { best = route }
                // The outside margin of a leaf column is clear of its incoming tree connectors.
                let margin =
                    side == .left
                    ? min(source.minX, target.minX) - extent.minX : extent.maxX - max(source.maxX, target.maxX)
                if route.hits == 0, side == outward, sameColumn, clearance == 16,
                    let a = layout.nodes[arrow.source], let b = layout.nodes[arrow.target],
                    a.depth > 0, b.depth > 0, a.side == b.side, a.children.isEmpty, b.children.isEmpty,
                    margin < MapMetrics.horizontalGap
                {
                    return finish(route)
                }
                if route.hits == 0 { break }
                envelope = envelope.union(route.blocked)
            }
        }
        return finish(best)
    }

    private struct Cubic {
        let start: CGPoint
        let first: CGPoint
        let last: CGPoint
        let end: CGPoint

        func point(at t: CGFloat) -> CGPoint {
            let u = 1 - t
            let w0 = u * u * u
            let w1 = 3 * u * u * t
            let w2 = 3 * u * t * t
            let w3 = t * t * t
            return CGPoint(
                x: w0 * start.x + w1 * first.x + w2 * last.x + w3 * end.x,
                y: w0 * start.y + w1 * first.y + w2 * last.y + w3 * end.y)
        }
    }

    private init(first: Cubic, last: Cubic, baseline: CGPoint, labelWidth: CGFloat) {
        self.baseline = baseline
        handle = first.end
        let a = first.start
        let b = last.end
        let curve = CGMutablePath()
        curve.move(to: a)
        curve.addCurve(to: handle, control1: first.first, control2: first.last)
        curve.addCurve(to: b, control1: last.first, control2: last.last)
        path = curve
        let dx = b.x - last.last.x
        let dy = b.y - last.last.y
        let tangent = max(0.001, hypot(dx, dy))
        let tipSize = min(CanvasStyle.relationshipArrowSize, max(2, hypot(b.x - a.x, b.y - a.y) * 0.6))
        let tx = dx / tangent * tipSize
        let ty = dy / tangent * tipSize
        let tip = CGMutablePath()
        tip.move(to: b.offset(-tx - ty / 2, -ty + tx / 2))
        tip.addLine(to: b)
        tip.addLine(to: b.offset(-tx + ty / 2, -ty - tx / 2))
        head = tip

        samples =
            (0...12).map { first.point(at: CGFloat($0) / 12) }
            + (1...12).map { last.point(at: CGFloat($0) / 12) }
        length = zip(samples, samples.dropFirst()).reduce(CGFloat.zero) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
        let height = CanvasStyle.relationshipLabelHeight
        var center = handle
        if labelWidth > 0 {
            let gap = CanvasStyle.relationshipLabelGap
            if abs(b.x - a.x) >= abs(b.y - a.y) {
                center.y += (handle.y <= baseline.y ? -1 : 1) * (gap + height / 2)
            } else {
                center.x += (handle.x >= baseline.x ? 1 : -1) * (gap + labelWidth / 2)
            }
        }
        labelFrame = CGRect(x: center.x - labelWidth / 2, y: center.y - height / 2, width: labelWidth, height: height)
        bounds = curve.boundingBoxOfPath.union(tip.boundingBoxOfPath).union(labelFrame).insetBy(dx: -2, dy: -2)
    }

    private var obstacleQuery: CGRect { bounds.insetBy(dx: -4, dy: -4) }

    private func obstacles(
        _ arrow: TopicRelationship, layout: MapLayout, drag: MapDragPreview?, source: CGRect, target: CGRect,
        index: RelationshipObstacleIndex?
    ) -> (count: Int, bounds: CGRect) {
        var count = 0
        var blocked = CGRect.null
        let query = obstacleQuery
        var nearby = index?.nodes(in: query) ?? layout.visibleNodes(in: query)
        if let drag {
            let movedQuery = query.offsetBy(dx: -drag.offset.width, dy: -drag.offset.height)
            nearby.removeAll(where: drag.movedIDs.contains)
            let moving = index?.nodes(in: movedQuery) ?? layout.visibleNodes(in: movedQuery)
            nearby += moving.filter(drag.movedIDs.contains)
        }
        for id in nearby where id != arrow.source && id != arrow.target {
            guard var frame = layout.nodes[id]?.frame else { continue }
            if let drag, drag.movedIDs.contains(id) {
                frame = frame.offsetBy(dx: drag.offset.width, dy: drag.offset.height)
            }
            if crosses(frame.insetBy(dx: -4, dy: -4)) || (labelFrame.width > 0 && labelFrame.intersects(frame)) {
                count += 1
                blocked = blocked.union(frame)
            }
        }
        for frame in [source, target] where crosses(frame) || (labelFrame.width > 0 && labelFrame.intersects(frame)) {
            count += 1
            blocked = blocked.union(frame)
        }
        return (count, blocked)
    }

    private func crosses(_ frame: CGRect) -> Bool {
        zip(samples, samples.dropFirst()).contains { a, b in
            let segment = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
            return frame.intersects(segment.insetBy(dx: -0.5, dy: -0.5))
        }
    }

    func contains(_ point: CGPoint, radius: CGFloat, showsLabel: Bool) -> Bool {
        guard bounds.insetBy(dx: -radius, dy: -radius).contains(point) else { return false }
        if showsLabel, labelFrame.width > 0, labelFrame.insetBy(dx: -2, dy: -2).contains(point) { return true }
        return [path, head].contains {
            $0.copy(strokingWithWidth: radius * 2, lineCap: .round, lineJoin: .round, miterLimit: 1).contains(point)
        }
    }
}
