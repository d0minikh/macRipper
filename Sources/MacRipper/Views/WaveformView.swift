import SwiftUI
import AppKit

/// Lets buttons outside the waveform zoom and scroll it.
@MainActor
final class WaveformController {
    weak var view: WaveformNSView?
    func zoomIn() { view?.zoom(by: 2, around: nil) }
    func zoomOut() { view?.zoom(by: 0.5, around: nil) }
    func zoomToFit() { view?.zoomToFit() }
    func reveal(_ start: Double, _ end: Double) { view?.reveal(start, end) }
}

/// The waveform of a side with its tracks: an overview of the whole side on top, the zoomable detail below.
struct WaveformEditor: NSViewRepresentable {
    struct Model: Equatable {
        var peaks: WaveformPeaks
        var duration: Double
        var tracks: [AnalogTrack]
        var numbers: [UUID: Int]
        var selection: Set<UUID>
        var playhead: Double
        var isPlaying: Bool
    }

    let model: Model
    let controller: WaveformController
    var onSeek: (Double) -> Void = { _ in }
    var onSelect: (UUID?, _ extend: Bool) -> Void = { _, _ in }
    var onMoveBoundary: (UUID, _ start: Bool, Double) -> Void = { _, _, _ in }
    var onPlayPause: () -> Void = {}
    var onPlayFrom: (Double) -> Void = { _ in }
    var onDelete: () -> Void = {}

    func makeNSView(context: Context) -> WaveformNSView {
        let view = WaveformNSView()
        controller.view = view
        return view
    }

    func updateNSView(_ view: WaveformNSView, context: Context) {
        controller.view = view
        view.callbacks = .init(seek: onSeek, select: onSelect, moveBoundary: onMoveBoundary, playPause: onPlayPause,
                               playFrom: onPlayFrom, delete: onDelete)
        view.update(model)
    }
}

final class WaveformNSView: NSView {
    struct Callbacks {
        var seek: (Double) -> Void
        var select: (UUID?, Bool) -> Void
        var moveBoundary: (UUID, Bool, Double) -> Void
        var playPause: () -> Void
        var playFrom: (Double) -> Void
        var delete: () -> Void
    }

    var callbacks = Callbacks(seek: { _ in }, select: { _, _ in }, moveBoundary: { _, _, _ in }, playPause: {},
                              playFrom: { _ in }, delete: {})
    private var model = WaveformEditor.Model(peaks: WaveformPeaks(), duration: 0, tracks: [], numbers: [:], selection: [],
                                             playhead: 0, isPlaying: false)
    /// Pixels per second in the detail view, and the time at its left edge.
    private var pixelsPerSecond: Double = 0
    private var offset: Double = 0
    private var drag: Drag?
    private var lastDuration: Double = 0
    /// The part of the view being drawn right now.
    private var drawingRect = NSRect.zero

    private enum Drag {
        case boundary(track: UUID, start: Bool, time: Double)
        case overview
        case scrub
    }

    private let overviewHeight: CGFloat = 36
    private let rulerHeight: CGFloat = 20
    private let maxPixelsPerSecond: Double = 400

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Waveform")
    }

    required init?(coder: NSCoder) { fatalError() }

    func update(_ new: WaveformEditor.Model) {
        let durationChanged = new.duration != lastDuration
        let old = model
        model = new
        if durationChanged || pixelsPerSecond == 0 {
            lastDuration = new.duration
            zoomToFit()
        }
        var scrolled = false
        // Keep the playhead in view while playing, page by page like Logic and GarageBand.
        if new.isPlaying, new.playhead != old.playhead {
            let visible = visibleDuration
            if new.playhead > offset + visible * 0.97 || new.playhead < offset {
                offset = clampOffset(new.playhead - visible * 0.03)
                scrolled = true
            }
        }
        if new.playhead != old.playhead, Int(new.playhead) != Int(old.playhead) {
            setAccessibilityValue("Playhead at \(AnalogFormat.time(new.playhead)) of \(AnalogFormat.time(new.duration))")
        }
        // Only the playhead moved (30 times a second while playing): redraw the strips it left and entered.
        var onlyPlayhead = old
        onlyPlayhead.playhead = new.playhead
        onlyPlayhead.isPlaying = new.isPlaying
        if !scrolled, !durationChanged, onlyPlayhead == new {
            if new.playhead != old.playhead {
                invalidatePlayhead(at: old.playhead)
                invalidatePlayhead(at: new.playhead)
            }
        } else {
            needsDisplay = true
        }
    }

    private func invalidatePlayhead(at time: Double) {
        let detailX = x(for: time), overview = overviewX(time)
        setNeedsDisplay(NSRect(x: detailX - 7, y: overviewHeight, width: 14, height: bounds.height - overviewHeight))
        setNeedsDisplay(NSRect(x: overview - 3, y: 0, width: 6, height: overviewHeight))
    }

    // MARK: Geometry

    private var detailRect: NSRect {
        NSRect(x: 0, y: overviewHeight + rulerHeight, width: bounds.width, height: max(0, bounds.height - overviewHeight - rulerHeight))
    }

    private var fitPixelsPerSecond: Double { model.duration > 0 ? Double(bounds.width) / model.duration : 1 }
    private var visibleDuration: Double { Double(bounds.width) / max(pixelsPerSecond, 0.0001) }

    private func x(for time: Double) -> CGFloat { CGFloat((time - offset) * pixelsPerSecond) }
    private func time(at x: CGFloat) -> Double { min(model.duration, max(0, offset + Double(x) / pixelsPerSecond)) }
    private func overviewX(_ time: Double) -> CGFloat { model.duration > 0 ? CGFloat(time / model.duration) * bounds.width : 0 }

    private func clampOffset(_ value: Double) -> Double { min(max(0, value), max(0, model.duration - visibleDuration)) }

    override func setFrameSize(_ newSize: NSSize) {
        let wasFit = abs(pixelsPerSecond - fitPixelsPerSecond) < 0.0001
        super.setFrameSize(newSize)
        if wasFit || pixelsPerSecond < fitPixelsPerSecond { pixelsPerSecond = fitPixelsPerSecond }
        offset = clampOffset(offset)
    }

    func zoomToFit() {
        pixelsPerSecond = fitPixelsPerSecond
        offset = 0
        needsDisplay = true
    }

    func zoom(by factor: Double, around point: CGFloat?) {
        let anchorX = point ?? (model.playhead >= offset && model.playhead <= offset + visibleDuration ? x(for: model.playhead) : bounds.midX)
        let anchorTime = offset + Double(anchorX) / pixelsPerSecond
        pixelsPerSecond = min(maxPixelsPerSecond, max(fitPixelsPerSecond, pixelsPerSecond * factor))
        offset = clampOffset(anchorTime - Double(anchorX) / pixelsPerSecond)
        needsDisplay = true
    }

    /// Scrolls so a time range comes into view, unless part of it is visible already (it was just clicked).
    func reveal(_ start: Double, _ end: Double) {
        guard end < offset || start > offset + visibleDuration else { return }
        offset = clampOffset(start - min(visibleDuration * 0.1, max(0, (visibleDuration - (end - start)) / 2)))
        needsDisplay = true
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        drawingRect = dirtyRect
        NSColor.textBackgroundColor.withAlphaComponent(0.35).setFill()
        dirtyRect.fill(using: .sourceOver)
        drawOverview(context)
        drawRuler(context)
        drawDetail(context)
    }

    private func trackColor(_ track: AnalogTrack, selected: Bool) -> NSColor {
        let index = model.numbers[track.id] ?? 0
        let base = NSColor.controlAccentColor
        return base.withAlphaComponent(selected ? 0.32 : (index % 2 == 0 ? 0.12 : 0.2))
    }

    private func drawOverview(_ context: CGContext) {
        let rect = NSRect(x: 0, y: 0, width: bounds.width, height: overviewHeight)
        NSColor.quaternaryLabelColor.withAlphaComponent(0.25).setFill()
        rect.fill(using: .sourceOver)
        for track in model.tracks {
            trackColor(track, selected: model.selection.contains(track.id)).setFill()
            NSRect(x: overviewX(track.start), y: 0, width: max(1, overviewX(track.end) - overviewX(track.start)),
                   height: overviewHeight).fill(using: .sourceOver)
        }
        drawPeaks(context, in: rect, from: 0, secondsPerPixel: model.duration / Double(max(bounds.width, 1)),
                  color: .secondaryLabelColor, highlightTracks: false)
        // The part shown in the detail view.
        let visible = NSRect(x: overviewX(offset), y: 1, width: max(4, overviewX(offset + visibleDuration) - overviewX(offset)),
                             height: overviewHeight - 2)
        if visibleDuration < model.duration - 0.01 {
            NSColor.labelColor.withAlphaComponent(0.08).setFill()
            NSBezierPath(roundedRect: visible, xRadius: 3, yRadius: 3).fill()
            NSColor.labelColor.withAlphaComponent(0.5).setStroke()
            let path = NSBezierPath(roundedRect: visible.insetBy(dx: 0.5, dy: 0.5), xRadius: 3, yRadius: 3)
            path.lineWidth = 1
            path.stroke()
        }
        NSColor.controlAccentColor.setFill()
        NSRect(x: overviewX(model.playhead) - 0.5, y: 0, width: 1, height: overviewHeight).fill(using: .sourceOver)
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: overviewHeight - 1, width: bounds.width, height: 1).fill(using: .sourceOver)
    }

    private func drawRuler(_ context: CGContext) {
        let top = overviewHeight
        // Up to an hour: a reel or a long tape side fitted into the view would otherwise get overlapping labels.
        let steps: [Double] = [0.1, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600]
        let step = steps.first { $0 * pixelsPerSecond >= 70 } ?? 7200
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        var t = (offset / step).rounded(.down) * step
        NSColor.tertiaryLabelColor.setFill()
        while t <= offset + visibleDuration {
            let x = self.x(for: t)
            NSRect(x: x, y: top + rulerHeight - 6, width: 1, height: 6).fill(using: .sourceOver)
            let label = AnalogFormat.time(t, tenths: step < 1) as NSString
            label.draw(at: NSPoint(x: x + 3, y: top + 3), withAttributes: attributes)
            t += step
        }
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: top + rulerHeight - 1, width: bounds.width, height: 1).fill(using: .sourceOver)
    }

    private func drawDetail(_ context: CGContext) {
        let rect = detailRect
        let titleAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.labelColor,
        ]
        for track in displayedTracks {
            let x0 = x(for: track.start), x1 = x(for: track.end)
            guard x1 >= 0, x0 <= bounds.width else { continue }
            let selected = model.selection.contains(track.id)
            trackColor(track, selected: selected).setFill()
            NSRect(x: x0, y: rect.minY, width: x1 - x0, height: rect.height).fill(using: .sourceOver)
            // Boundary handles.
            (selected ? NSColor.controlAccentColor : NSColor.controlAccentColor.withAlphaComponent(0.6)).setFill()
            NSRect(x: x0, y: rect.minY, width: 2, height: rect.height).fill(using: .sourceOver)
            NSRect(x: x1 - 2, y: rect.minY, width: 2, height: rect.height).fill(using: .sourceOver)
            let number = model.numbers[track.id].map { "\($0)  " } ?? ""
            let title = "\(number)\(track.title.isEmpty ? "Untitled" : track.title)" as NSString
            let labelX = max(x0, 0) + 6
            if x1 - labelX > 30 {
                title.draw(with: NSRect(x: labelX, y: rect.minY + 4, width: x1 - labelX - 6, height: 16),
                           options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: titleAttributes)
            }
        }
        drawPeaks(context, in: rect.insetBy(dx: 0, dy: 22).offsetBy(dx: 0, dy: 8), from: offset,
                  secondsPerPixel: 1 / pixelsPerSecond, color: .labelColor, highlightTracks: true)
        // Playhead.
        let px = x(for: model.playhead)
        if px >= -1, px <= bounds.width + 1 {
            NSColor.controlAccentColor.setFill()
            NSRect(x: px - 0.75, y: overviewHeight, width: 1.5, height: bounds.height - overviewHeight).fill(using: .sourceOver)
            let knob = NSBezierPath()
            knob.move(to: NSPoint(x: px - 5, y: overviewHeight + rulerHeight - 8))
            knob.line(to: NSPoint(x: px + 5, y: overviewHeight + rulerHeight - 8))
            knob.line(to: NSPoint(x: px, y: overviewHeight + rulerHeight - 1))
            knob.close()
            knob.fill()
        }
    }

    /// Tracks as drawn, with a boundary being dragged at its new place.
    private var displayedTracks: [AnalogTrack] {
        guard case .boundary(let id, let start, let time) = drag else { return model.tracks }
        return model.tracks.map { track in
            guard track.id == id else { return track }
            var moved = track
            if start { moved.start = min(time, track.end - 0.5) } else { moved.end = max(time, track.start + 0.5) }
            return moved
        }
    }

    private func drawPeaks(_ context: CGContext, in rect: NSRect, from start: Double, secondsPerPixel: Double,
                           color: NSColor, highlightTracks: Bool) {
        let peaks = model.peaks.peak
        guard !peaks.isEmpty, secondsPerPixel > 0 else { return }
        let bps = WaveformPeaks.bucketsPerSecond
        let mid = rect.midY, half = rect.height / 2
        let tracks = model.tracks
        // Only the columns that need drawing; while playing that is a few pixels around the playhead.
        let dirty = drawingRect
        let firstColumn = max(0, Int((dirty.minX - rect.minX).rounded(.down)))
        let lastColumn = min(Int(rect.width), Int((dirty.maxX - rect.minX).rounded(.up)))
        guard firstColumn < lastColumn else { return }
        // One path per color, stroked once: far cheaper than a stroke per column.
        let inside = CGMutablePath(), outside = CGMutablePath()
        var trackIndex = 0
        for column in firstColumn..<lastColumn {
            let t0 = start + Double(column) * secondsPerPixel
            let t1 = t0 + secondsPerPixel
            let b0 = Int(t0 * bps)
            guard b0 < peaks.count else { break }
            let b1 = min(peaks.count, max(b0 + 1, Int(t1 * bps)))
            var value: Float = 0
            for b in max(0, b0)..<b1 where peaks[b] > value { value = peaks[b] }
            let h = max(0.5, CGFloat(min(1, value)) * half)
            var isInside = false
            if highlightTracks {
                while trackIndex < tracks.count, tracks[trackIndex].end < t0 { trackIndex += 1 }
                isInside = trackIndex < tracks.count && tracks[trackIndex].start <= t0
            }
            let x = rect.minX + CGFloat(column) + 0.5
            let path = isInside ? inside : outside
            path.move(to: CGPoint(x: x, y: mid - h))
            path.addLine(to: CGPoint(x: x, y: mid + h))
        }
        context.setLineWidth(1)
        if highlightTracks {
            context.addPath(inside)
            context.setStrokeColor(NSColor.labelColor.withAlphaComponent(0.75).cgColor)
            context.strokePath()
            context.addPath(outside)
            context.setStrokeColor(NSColor.secondaryLabelColor.withAlphaComponent(0.45).cgColor)
        } else {
            context.addPath(outside)
            context.setStrokeColor(color.withAlphaComponent(0.6).cgColor)
        }
        context.strokePath()
    }

    // MARK: Mouse and keyboard

    private func boundary(at point: NSPoint) -> (UUID, Bool)? {
        guard detailRect.contains(point) else { return nil }
        var best: (UUID, Bool, CGFloat)?
        for track in model.tracks {
            for (isStart, time) in [(true, track.start), (false, track.end)] {
                let distance = abs(x(for: time) - point.x)
                if distance <= 5, distance < (best?.2 ?? .infinity) { best = (track.id, isStart, distance) }
            }
        }
        return best.map { ($0.0, $0.1) }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                       owner: self))
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if boundary(at: point) != nil { NSCursor.resizeLeftRight.set() } else { NSCursor.arrow.set() }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        if point.y < overviewHeight {
            drag = .overview
            centerOverview(on: point.x)
            return
        }
        if let (id, isStart) = boundary(at: point) {
            // Starts at the boundary's own time: a click without dragging must not move it to the pointer (and add an
            // undo step for that).
            let track = model.tracks.first { $0.id == id }
            drag = .boundary(track: id, start: isStart, time: (isStart ? track?.start : track?.end) ?? time(at: point.x))
            callbacks.select(id, false)
            return
        }
        let t = time(at: point.x)
        if event.clickCount == 2 {
            callbacks.playFrom(t)
            return
        }
        drag = .scrub
        callbacks.seek(t)
        let hit = model.tracks.first { $0.start <= t && t <= $0.end }
        callbacks.select(hit?.id, event.modifierFlags.contains(.command) || event.modifierFlags.contains(.shift))
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        switch drag {
        case .overview:
            centerOverview(on: point.x)
        case .boundary(let id, let start, _):
            drag = .boundary(track: id, start: start, time: snapped(time(at: point.x)))
            autoscroll(at: point.x)
            needsDisplay = true
        case .scrub:
            callbacks.seek(time(at: point.x))
            autoscroll(at: point.x)
        case nil:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        if case .boundary(let id, let start, let time) = drag { callbacks.moveBoundary(id, start, time) }
        drag = nil
        needsDisplay = true
    }

    /// Boundaries snap to the quietest moment within 30 ms, so a cut rarely lands on a loud sample.
    private func snapped(_ time: Double) -> Double {
        let rms = model.peaks.rms
        let bps = WaveformPeaks.bucketsPerSecond
        guard !rms.isEmpty else { return time }
        // Clamped: a side can be a little longer than its overview, and a lower bound above the upper one traps.
        let center = min(max(0, Int(time * bps)), rms.count - 1)
        let range = max(0, center - 3)...min(rms.count - 1, center + 3)
        guard let quietest = range.min(by: { rms[$0] < rms[$1] }) else { return time }
        return pixelsPerSecond > 150 ? time : Double(quietest) / bps
    }

    private func autoscroll(at x: CGFloat) {
        if x < 10 { offset = clampOffset(offset - visibleDuration * 0.02) }
        if x > bounds.width - 10 { offset = clampOffset(offset + visibleDuration * 0.02) }
    }

    private func centerOverview(on x: CGFloat) {
        let t = Double(x / max(bounds.width, 1)) * model.duration
        offset = clampOffset(t - visibleDuration / 2)
        needsDisplay = true
    }

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) || event.modifierFlags.contains(.option) {
            let factor = pow(1.01, Double(event.scrollingDeltaY))
            zoom(by: factor, around: convert(event.locationInWindow, from: nil).x)
            return
        }
        let dx = event.scrollingDeltaX, dy = event.scrollingDeltaY
        let delta = abs(dx) > abs(dy) ? dx : dy
        let pixels = event.hasPreciseScrollingDeltas ? delta : delta * 12
        offset = clampOffset(offset - Double(pixels) / pixelsPerSecond)
        needsDisplay = true
    }

    override func magnify(with event: NSEvent) {
        zoom(by: 1 + Double(event.magnification), around: convert(event.locationInWindow, from: nil).x)
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 49: callbacks.playPause()                                    // space
        case 123: callbacks.seek(max(0, model.playhead - (event.modifierFlags.contains(.shift) ? 10 : 1)))
        case 124: callbacks.seek(min(model.duration, model.playhead + (event.modifierFlags.contains(.shift) ? 10 : 1)))
        case 51, 117: callbacks.delete()                                  // delete, forward delete
        default: super.keyDown(with: event)
        }
    }
}
