import CoreGraphics
import Foundation

struct GlassFrame: Equatable, Sendable {
    static let mostBytes = 6_000_000.0
    static let still: Float = 30

    let size: CGSize
    let scale: CGFloat

    init(size: CGSize, scale: CGFloat) {
        self.size = size
        let points = max(1, size.width * size.height)
        self.scale = min(scale, (Self.mostBytes / 4 / points).squareRoot())
    }

    var width: Int { max(1, Int((size.width * scale).rounded())) }
    var height: Int { max(1, Int((size.height * scale).rounded())) }
}

struct GlassPainter: Sendable {
    typealias Point = SIMD2<Float>
    typealias Ink = SIMD3<Float>

    static let mostPlaces: Float = 60_000
    private static let depth: Float = 26
    private static let bend: Float = 92
    static let bright: Float = 12
    private static let reach: Float = 120

    private let look: GlassLook
    private let inks: [Ink]
    private let calm: [Ink]
    private let limit: Float
    private let time: Float
    private let size: Point
    private let step: Float

    init(_ look: GlassLook, size: CGSize, time: Float = GlassFrame.still) {
        self.look = look
        self.time = time
        self.size = Point(Float(size.width), Float(size.height))
        step = max(3, (self.size.x * self.size.y / Self.mostPlaces).squareRoot())
        inks = look.colors.map { Ink(GlassLook.parts($0)) }
        calm = look.calm.map { Ink(GlassLook.parts($0)) }
        limit = Float(look.limit)
    }

    static func image(_ look: GlassLook, _ frame: GlassFrame, time: Float = GlassFrame.still)
        -> CGImage?
    {
        GlassPainter(look, size: frame.size, time: time).image(frame)
    }

    static func drawn(_ look: GlassLook, _ frame: GlassFrame) async -> CGImage? {
        let work = Task.detached(priority: .userInitiated) { image(look, frame) }
        return await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
    }

    var places: Int { columns * rows }
    private var columns: Int { Int(size.x / step) + 2 }
    private var rows: Int { Int(size.y / step) + 2 }

    private struct Maps: @unchecked Sendable {
        let columns: Int
        let rows: Int
        let step: Float
        let middle: UnsafeMutablePointer<Ink>
        let near: UnsafeMutablePointer<Ink>
        let edge: UnsafeMutablePointer<Ink>
        private let memory: UnsafeMutableRawPointer

        init?(columns: Int, rows: Int, step: Float) {
            let count = columns * rows
            let bytes = count * 3 * MemoryLayout<Ink>.stride
            guard let memory = GlassPainter.memory(bytes) else { return nil }
            self.memory = memory
            self.columns = columns
            self.rows = rows
            self.step = step
            middle = memory.bindMemory(to: Ink.self, capacity: count * 3)
            near = middle + count
            edge = near + count
        }

        func letGo() { munmap(memory, columns * rows * 3 * MemoryLayout<Ink>.stride) }

        @inline(__always)
        func ink(_ map: UnsafeMutablePointer<Ink>, at place: Point) -> Ink {
            let x = min(max(place.x / step, 0), Float(columns - 1) - 0.001)
            let y = min(max(place.y / step, 0), Float(rows - 1) - 0.001)
            let column = Int(x)
            let row = Int(y)
            let first = map + row * columns + column
            let across = x - Float(column)
            let top = mix(first[0], first[1], across)
            let bottom = mix(first[columns], first[columns + 1], across)
            return mix(top, bottom, y - Float(row))
        }
    }

    private static func memory(_ bytes: Int) -> UnsafeMutableRawPointer? {
        let memory = mmap(nil, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0)
        return memory == MAP_FAILED ? nil : memory
    }

    private struct Pixels: @unchecked Sendable {
        let start: UnsafeMutablePointer<UInt32>
        let count: Int

        init?(_ count: Int) {
            guard let memory = GlassPainter.memory(count * 4) else { return nil }
            start = memory.bindMemory(to: UInt32.self, capacity: count)
            self.count = count
        }

        func letGo() { munmap(start, count * 4) }

        func picture(width: Int, height: Int) -> CGImage? {
            let release: CGDataProviderReleaseDataCallback = { _, raw, size in
                munmap(UnsafeMutableRawPointer(mutating: raw), size)
            }
            guard
                let provider = CGDataProvider(
                    dataInfo: nil,
                    data: start,
                    size: count * 4,
                    releaseData: release
                )
            else {
                munmap(start, count * 4)
                return nil
            }
            guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
            return CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGBitmapInfo(
                    rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue
                        | CGBitmapInfo.byteOrder32Little.rawValue
                ),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
            )
        }
    }

    private func makeMaps() -> Maps? {
        let columns = columns
        guard let maps = Maps(columns: columns, rows: rows, step: step) else { return nil }
        let isDone = Self.paint(rows) { row in
            for column in 0..<columns {
                let place = Point(Float(column), Float(row)) * step
                let inks = liquid(at: place, isNearRim: inset(of: place) < Self.reach)
                let index = row * columns + column
                maps.middle[index] = inks.middle
                maps.near[index] = inks.near
                maps.edge[index] = inks.edge
            }
        }
        guard isDone else {
            maps.letGo()
            return nil
        }
        return maps
    }

    private static func paint(_ rows: Int, _ row: @Sendable (Int) -> Void) -> Bool {
        let hands = 4
        let share = 16
        for start in stride(from: 0, to: rows, by: hands * share) {
            if Task.isCancelled { return false }
            DispatchQueue.concurrentPerform(iterations: hands) { hand in
                let first = min(start + hand * share, rows)
                for index in first..<min(first + share, rows) { row(index) }
            }
        }
        return true
    }

    @inline(__always)
    private func inset(of place: Point) -> Float {
        let far = size - place
        return min(min(place.x, far.x), min(place.y, far.y))
    }

    private func liquid(at place: Point, isNearRim: Bool)
        -> (middle: Ink, near: Ink, edge: Ink)
    {
        let p = place / 520
        let q = Point(
            Self.clouds(p * 1.1 + time * 0.035),
            Self.clouds(p * 1.1 + Point(5.2, 1.3) - time * 0.03)
        )
        let r = p + look.warp * (q - 0.5)
        let first = Self.smooth(0.3, 0.62, Self.clouds(r * 1.4 + 2))
        let second = Self.smooth(0.42, 0.72, Self.clouds(r * 1.1 + Point(8, 3)))
        let third = Self.smooth(0.5, 0.78, q.x) * 0.8
        let wave = sinf((r.x * 0.9 + r.y * 1.9 + q.y * 2.6) * 4.6 + time * 0.12)
        let up = 0.5 + 0.5 * wave
        let down = 0.5 - 0.5 * wave
        let bow = Self.rainbow(r.x * 0.55 + r.y * 0.5 + q.x * 1.5 + time * 0.01)
        let wide = powf(up, 7)
        let thin = powf(up, 34)
        let glow = look.rainbow < 0 ? powf(up, 16) : 0
        func mixed(_ c2: Ink, _ c3: Ink, near: Float, shine: Ink) -> Ink {
            var ink = Self.mix(inks[0], inks[1], first)
            ink = Self.mix(ink, c2, second)
            ink = Self.mix(ink, c3, third)
            ink *= 1 - look.streaks * 0.42 * down * down
            ink = Self.mix(ink, c3, look.streaks * (0.3 + 0.45 * near) * wide)
            ink += look.streaks * (0.08 + 0.3 * near) * thin * shine
            if look.rainbow > 0 {
                let tinted = ink * Self.mix(Ink(repeating: 1), bow * 0.55 + 0.62, 0.75)
                ink = Self.mix(ink, tinted, look.rainbow * (0.45 + 0.55 * near))
            } else {
                ink += -look.rainbow * bow * glow * (0.05 + 0.5 * near)
            }
            return ink
        }
        let middle = readable(mixed(calm[0], calm[1], near: 0, shine: calm[1]))
        guard isNearRim else { return (middle, middle, middle) }
        return (
            middle,
            readable(mixed(calm[0], calm[1], near: 1, shine: calm[1])),
            mixed(inks[2], inks[3], near: 1, shine: Ink(repeating: 1))
        )
    }

    private func readable(_ ink: Ink) -> Ink {
        let light = Self.linear(ink)
        let level = 0.2126 * light.x + 0.7152 * light.y + 0.0722 * light.z
        if look.isDark {
            let knee = limit * 0.55
            guard level > knee else { return ink }
            let room = limit - knee
            let wanted = knee + room * (1 - expf(-(level - knee) / room))
            return Self.encoded(light * (wanted / level))
        }
        let room: Float = 0.12
        let knee = limit + room
        guard level < knee else { return ink }
        let wanted = knee - room * (1 - expf(-(knee - level) / room))
        let lift = (wanted - level) / max(1 - level, 0.0001)
        return Self.encoded(Self.mix(light, Ink(repeating: 1), lift))
    }

    private func image(_ frame: GlassFrame) -> CGImage? {
        guard let maps = makeMaps() else { return nil }
        defer { maps.letGo() }
        let width = frame.width
        let height = frame.height
        let scale = Float(frame.scale)
        guard let pixels = Pixels(width * height) else { return nil }
        let isDone = Self.paint(height) { y in
            for x in 0..<width {
                let place = Point(Float(x) + 0.5, Float(y) + 0.5) / scale
                let grain = (Self.hash(Point(Float(x), Float(y))) - 0.5) / 200
                pixels.start[y * width + x] =
                    inset(of: place) > Self.depth
                    ? Self.pixel(maps.ink(maps.middle, at: place) + grain, 1)
                    : rim(at: place, maps, scale: scale, grain: grain)
            }
        }
        guard isDone else {
            pixels.letGo()
            return nil
        }
        return pixels.picture(width: width, height: height)
    }

    private func rim(
        at place: Point,
        _ maps: Maps,
        scale: Float,
        grain: Float
    ) -> UInt32 {
        let corner = Float(PanelMetrics.corner)
        let half = size / 2
        let offset = place - half
        let side = Point(offset.x < 0 ? -1 : 1, offset.y < 0 ? -1 : 1)
        let q = offset * side - half + corner
        let out = Point(max(q.x, 0), max(q.y, 0))
        let reach = (out * out).sum().squareRoot()
        let distance = reach + min(max(q.x, q.y), 0) - corner
        let cover = Self.smooth(0.5, -0.5, distance * scale)
        guard cover > 0 else { return 0 }
        let normal =
            reach > 0 ? out / reach * side : q.x > q.y ? Point(side.x, 0) : Point(0, side.y)
        let depth = max(-distance, 0)
        let near = 1 - min(depth / Self.depth, 1)
        let cube = near * near * near
        let shift = cube * Self.bend
        let free = Self.smooth(Self.bright, 2, depth)
        func look(_ amount: Float) -> Ink {
            let from = place - normal * shift * amount
            let calm = Self.mix(
                maps.ink(maps.middle, at: from),
                maps.ink(maps.near, at: from),
                near
            )
            guard free > 0 else { return calm }
            return Self.mix(calm, maps.ink(maps.edge, at: from), free)
        }
        let center = look(1)
        var ink = Ink(look(0.8).x, center.y, look(1.2).z)
        let toLight = Point(size.x * 0.15, -60) - half
        let facing = (normal * toLight).sum() / (toLight * toLight).sum().squareRoot()
        let lit = powf(abs(facing), 2.5)
        let turn = atan2f(normal.y, normal.x) / 6.2832 + (place * Point(0.6, 0.4)).sum() / 520 * 0.9
        let bow = Self.rainbow(turn + time * 0.02)
        let shine = Self.mix(
            Ink(repeating: 1),
            bow * 1.25,
            min(abs(self.look.rainbow), 1) * 0.62 + 0.1
        )
        let inner = Self.smooth(Self.bright, 0, depth)
        ink += shine * (cube * (0.1 + 0.34 * lit) * (self.look.rainbow < -0.1 ? 1.25 : 1) * inner)
        ink += shine * (Self.smooth(1.6, 0, abs(depth - 1.3)) * (0.2 + 0.95 * lit))
        ink -= 0.1 * Self.smooth(3, 0, abs(depth - 5)) * (1 - lit)
        return Self.pixel(ink + grain, cover)
    }

    @inline(__always)
    private static func pixel(_ ink: Ink, _ cover: Float) -> UInt32 {
        let part = (ink.clamped(lowerBound: Ink(), upperBound: Ink(repeating: 1)) * cover * 255)
            .rounded(.toNearestOrAwayFromZero)
        return UInt32(cover * 255 + 0.5) << 24 | UInt32(part.x) << 16 | UInt32(part.y) << 8
            | UInt32(part.z)
    }

    @inline(__always)
    private static func hash(_ point: Point) -> Float {
        var p = point * Point(123.34, 345.45)
        p -= p.rounded(.down)
        p += (p * (p + 34.345)).sum()
        let value = p.x * p.y
        return value - value.rounded(.down)
    }

    @inline(__always)
    private static func noise(_ point: Point) -> Float {
        let cell = point.rounded(.down)
        var f = point - cell
        f = f * f * f * (f * (f * 6 - 15) + 10)
        let a = hash(cell)
        let b = hash(cell + Point(1, 0))
        let c = hash(cell + Point(0, 1))
        let d = hash(cell + Point(1, 1))
        let top = a + (b - a) * f.x
        let bottom = c + (d - c) * f.x
        return top + (bottom - top) * f.y
    }

    private static func clouds(_ point: Point) -> Float {
        var p = point
        var sum: Float = 0
        var share: Float = 0.55
        for _ in 0..<3 {
            sum += share * noise(p)
            p = Point(1.6 * p.x - 1.1 * p.y, 1.1 * p.x + 1.6 * p.y) + 3.1
            share *= 0.45
        }
        return sum
    }

    private static func rainbow(_ turn: Float) -> Ink {
        Ink(cosf(6.2832 * turn), cosf(6.2832 * (turn + 0.33)), cosf(6.2832 * (turn + 0.67))) * 0.5
            + 0.5
    }

    @inline(__always)
    private static func mix(_ a: Ink, _ b: Ink, _ share: Float) -> Ink { a + (b - a) * share }

    @inline(__always)
    private static func smooth(_ from: Float, _ to: Float, _ value: Float) -> Float {
        let t = min(max((value - from) / (to - from), 0), 1)
        return t * t * (3 - 2 * t)
    }

    private static func linear(_ ink: Ink) -> Ink {
        func part(_ value: Float) -> Float {
            let value = min(max(value, 0), 1)
            return value <= 0.04045 ? value / 12.92 : powf((value + 0.055) / 1.055, 2.4)
        }
        return Ink(part(ink.x), part(ink.y), part(ink.z))
    }

    private static func encoded(_ ink: Ink) -> Ink {
        func part(_ value: Float) -> Float {
            let value = min(max(value, 0), 1)
            return value <= 0.0031308 ? value * 12.92 : 1.055 * powf(value, 1 / 2.4) - 0.055
        }
        return Ink(part(ink.x), part(ink.y), part(ink.z))
    }
}
