import CoreGraphics
import Foundation
import Metal
import QuartzCore
import Testing
@testable import DEChartEngine

@MainActor
@Suite(.serialized) struct ChartShaderTests {
    static let width = 320, height = 200

    // MARK: Helpers

    static func manifest(_ id: String, strengthKey: String? = nil, on: Bool = true, _ parameters: [EffectParameter] = []) -> EffectManifest {
        EffectManifest(id: id, name: id.capitalized, summary: "", enabledByDefault: on, strengthKey: strengthKey, parameters: parameters)
    }

    static let invert = ChartShader(manifest: manifest("invert"), source: """
        float4 effect(float4 color, ChartInput in, Params p) {
            return float4(1.0 - color.rgb, color.a);
        }
        """)

    /// Shows the pixel `offset` to the right.
    static let shift = ChartShader(manifest: manifest("shift", [.float("offset", "Offset", default: 10, range: 0...100, help: "")]), source: """
        float4 effect(float4 color, ChartInput in, Params p, ChartFrame frame) {
            return frame.sample((in.position + float2(p.offset, 0.0)) / in.size);
        }
        """, reads: .frame)

    private func makeRenderer(_ shaders: [ChartShader] = []) async throws -> ChartRenderer {
        let renderer = ChartRenderer()
        try #require(renderer.isReady)
        renderer.candles = ChartRendererTests.candles
        renderer.series = .candlesAndLine
        renderer.viewport = ChartViewport(visibleCount: 45)
        renderer.shaders = shaders
        for status in await renderer.prepareShaders() { #expect(status.state == .ready, "\(String(describing: status.error))") }
        return renderer
    }

    private func pixels(_ renderer: ChartRenderer, width: Int = width, height: Int = height, time: Float = 0) throws -> [UInt8] {
        try ChartRendererTests.pixels(try #require(renderer.snapshot(width: width, height: height, time: time)))
    }

    private static func inverted(_ p: [UInt8]) -> [UInt8] {
        p.enumerated().map { $0.offset % 4 == 3 ? $0.element : 255 - $0.element }
    }

    private static func shifted(_ p: [UInt8], by offset: Int) -> [UInt8] {
        var out = p
        for y in 0..<height { for x in 0..<width { for c in 0..<4 {
            out[(y * width + x) * 4 + c] = p[(y * width + min(x + offset, width - 1)) * 4 + c]
        } } }
        return out
    }

    private static func maxDifference(_ a: [UInt8], _ b: [UInt8]) -> Int {
        a.count == b.count ? zip(a, b).reduce(0) { max($0, abs(Int($1.0) - Int($1.1))) } : 256
    }

    private static func at(_ p: [UInt8], _ x: Int, _ y: Int, width: Int = width) -> [Int] {
        (0..<4).map { Int(p[(y * width + x) * 4 + $0]) }
    }

    // MARK: What is drawn

    @Test func pixelEffectChangesEveryPixel() async throws {
        let plain = try pixels(try await makeRenderer())
        let result = try pixels(try await makeRenderer([Self.invert]))
        #expect(Self.maxDifference(result, Self.inverted(plain)) <= 1)
    }

    @Test func frameEffectReadsNeighbors() async throws {
        let plain = try pixels(try await makeRenderer())
        let result = try pixels(try await makeRenderer([Self.shift]))
        #expect(Self.maxDifference(result, Self.shifted(plain, by: 10)) <= 1)
        #expect(result != plain)
    }

    /// Pixel effects before, between and after frame effects, so both textures and all pass kinds are used.
    @Test func mixedChainsRunInOrder() async throws {
        let plain = try pixels(try await makeRenderer())
        var shift2 = Self.shift, invert2 = Self.invert, invert3 = Self.invert, shift3 = Self.shift
        shift2.manifest.id = "shift2"; shift3.manifest.id = "shift3"; invert2.manifest.id = "invert2"; invert3.manifest.id = "invert3"
        let dim = ChartShader(manifest: Self.manifest("dim"), source: "float4 effect(float4 c, ChartInput in, Params p) { return float4(c.rgb * 0.5, c.a); }")
        let result = try pixels(try await makeRenderer([Self.invert, Self.shift, invert2, shift2, shift3, dim, invert3]))
        let expected = Self.inverted(Self.shifted(plain, by: 30).enumerated().map { $0.offset % 4 == 3 ? $0.element : UInt8((Double($0.element) / 2).rounded()) })
        #expect(Self.maxDifference(result, expected) <= 1)
        // Dimming after the inversion instead gives another picture, so the order matters.
        let other = try pixels(try await makeRenderer([Self.invert, dim]))
        #expect(Self.maxDifference(other, try pixels(try await makeRenderer([dim, Self.invert]))) > 50)
    }

    @Test func parametersArriveByName() async throws {
        let shader = ChartShader(manifest: Self.manifest("params", [
            .float("amount", "Amount", default: 0.25, range: 0...1, help: ""),
            .toggle("flag", "Flag", default: false, help: ""),
            .color("tint", "Tint", default: [0.2, 0.4, 0.6, 0.8], help: ""),
            .float("second", "Second", default: 0.75, range: 0...1, help: ""),
        ]), source: """
            float4 effect(float4 color, ChartInput in, Params p) {
                float4 columns[4] = { float4(p.amount), float4(p.flag ? 1.0 : 0.0), p.tint, float4(p.second) };
                return float4(columns[min(int(in.uv.x * 4.0), 3)].rgb, in.uv.y < 0.5 ? 1.0 : p.tint.a);
            }
            """)
        let renderer = try await makeRenderer([shader])
        func columns() throws -> [[Int]] {
            let p = try pixels(renderer)
            return (0..<4).map { Array(Self.at(p, Self.width / 8 + $0 * Self.width / 4, 20).prefix(3)) }
        }
        #expect(try columns() == [[64, 64, 64], [0, 0, 0], [51, 102, 153], [191, 191, 191]])
        renderer.effects = ChartEffects.standard.adding([shader.manifest])
        renderer.effects.set(.float(9), "params", "amount") // clamped to 1
        renderer.effects.set(.toggle(true), "params", "flag")
        renderer.effects.set(.color([1, 0, 0, 1]), "params", "tint")
        #expect(try columns() == [[255, 255, 255], [255, 255, 255], [255, 0, 0], [191, 191, 191]])
        #expect(renderer.shaderStatus.map(\.state) == [.ready])
    }

    @Test func inputDescribesTheFrame() async throws {
        let shader = ChartShader(manifest: Self.manifest("input", [.float("show", "Show", default: 0, range: 0...3, help: "")]), source: """
            float4 effect(float4 color, ChartInput in, Params p) {
                if (p.show < 0.5) return float4(in.uv, 0.0, 1.0);
                if (p.show < 1.5) return float4(in.position / in.size, in.scale / 10.0, 1.0);
                if (p.show < 2.5) return float4(in.direction * 0.5 + 0.5, in.change + 0.5, in.time / 10.0, 1.0);
                return float4(in.background.rgb, 1.0);
            }
            """)
        let renderer = try await makeRenderer([shader])
        renderer.effects = ChartEffects.standard.adding([shader.manifest])
        let uv = try pixels(renderer)
        #expect(Self.at(uv, 0, 0)[0] <= 1 && Self.at(uv, 0, 0)[1] <= 1) // top left
        #expect(Self.at(uv, Self.width - 1, 0)[0] >= 254 && Self.at(uv, 0, Self.height - 1)[1] >= 254)
        renderer.effects.set(.float(1), "input", "show")
        let position = try pixels(renderer)
        #expect(Self.at(position, Self.width - 1, 0)[0] >= 254 && Self.at(position, 5, 5)[2] == 51)
        renderer.effects.set(.float(2), "input", "show")
        let down = Self.at(try pixels(renderer, time: 5), 5, 5)
        #expect(down[0] == 0 && down[1] < 127 && down[1] > 100 && down[2] == 128) // the last test candle falls by 2 of about 45
        renderer.candles.append(ChartCandle(time: Date(timeIntervalSince1970: 3000), open: 130, high: 141, low: 129, close: 140))
        let up = Self.at(try pixels(renderer, time: 5), 5, 5)
        #expect(up[0] == 255 && up[1] > 150)
        renderer.effects.set(.float(3), "input", "show")
        #expect(Array(Self.at(try pixels(renderer), 5, 5).prefix(3)) == [13, 15, 20])
    }

    /// The marker an effect draws at `lastPrice` lands on the engine's own last-price line and the newest candle.
    @Test func lastPriceIsWhereTheChartDrawsIt() async throws {
        let marker = ChartShader(manifest: Self.manifest("marker"), source: """
            float4 effect(float4 color, ChartInput in, Params p) {
                return all(abs(in.position - in.lastPrice) <= 0.5) ? float4(1.0, 0.0, 1.0, 1.0) : color * float4(0.5, 0.5, 0.5, 1.0);
            }
            """)
        let renderer = try await makeRenderer([marker])
        renderer.series = .candles
        renderer.effects.setEnabled(false, "grid")
        let p = try pixels(renderer)
        let found = (0..<(Self.width * Self.height)).filter { p[$0 * 4] == 255 && p[$0 * 4 + 1] == 0 && p[$0 * 4 + 2] == 255 }
        let first = try #require(found.first)
        let x = first % Self.width, y = first / Self.width
        // Newest of 40 candles; the right edge is where ChartViewport puts it.
        let (lo, hi) = renderer.viewport.visibleRange(candleCount: 40)
        #expect(abs(Double(x) - (39.5 - lo) / (hi - lo) * Double(Self.width)) <= 1)
        // The dashed price line is the only thing drawn at the left edge.
        let plain = try pixels(try await { let r = try await makeRenderer(); r.series = .candles; r.effects.setEnabled(false, "grid"); return r }())
        let line = try #require((0..<Self.height).first { Self.at(plain, 1, $0) != Self.at(plain, 1, 0) })
        #expect(abs(y - line) <= 1)
    }

    @Test func blurSpreadsLightEvenlyAndPrefilterChoosesIt() async throws {
        // Draws a white square in the middle of a gray chart, then blurs it.
        let square = ChartShader(manifest: Self.manifest("square"), source: """
            float4 effect(float4 color, ChartInput in, Params p) {
                float2 d = abs(in.position - in.size * 0.5);
                return max(d.x, d.y) < 16.0 ? float4(1.0) : float4(0.2, 0.2, 0.2, 1.0);
            }
            """)
        func blur(prefilter: String) -> ChartShader {
            ChartShader(manifest: Self.manifest("blur\(prefilter.count)", [.float("radius", "Radius", default: 16, range: 0...200, help: "")]), source: prefilter + """

                float4 effect(float4 color, ChartInput in, Params p, ChartFrame frame) { return float4(frame.blurred(in.uv, p.radius).rgb, 1.0); }
                """, reads: .frame)
        }
        let p = try pixels(try await makeRenderer([square, blur(prefilter: "")]))
        let cx = Self.width / 2, cy = Self.height / 2
        let center = Self.at(p, cx, cy)[0]
        #expect(center > 150)
        for d in [10, 20, 40] {
            let around = [Self.at(p, cx + d, cy)[0], Self.at(p, cx - 1 - d, cy)[0], Self.at(p, cx, cy + d)[0], Self.at(p, cx, cy - 1 - d)[0]]
            #expect(around.max()! - around.min()! <= 3, "\(d): \(around)")
            #expect(around[0] < center)
        }
        #expect(abs(Self.at(p, 4, 4)[0] - 51) <= 1) // far away the gray is unchanged

        // Only what passes the threshold is blurred: the gray around it goes to black.
        let bright = "float4 prefilter(float4 color, ChartInput in, Params p) { return color * step(0.5, color.r); }"
        let b = try pixels(try await makeRenderer([square, blur(prefilter: bright)]))
        #expect(Self.at(b, 4, 4)[0] == 0 && Self.at(b, cx, cy)[0] > 100)
    }

    @Test func timeAnimatesTheEffect() async throws {
        let pulse = ChartShader(manifest: Self.manifest("pulse"), source: "float4 effect(float4 c, ChartInput in, Params p) { return float4(fract(in.time), 0, 0, 1); }")
        let renderer = try await makeRenderer([pulse])
        #expect(Self.at(try pixels(renderer, time: 0.25), 9, 9)[0] == 64)
        #expect(Self.at(try pixels(renderer, time: 7.75), 9, 9)[0] == 191)
    }

    // MARK: Off means off

    @Test func chartsWithoutActiveEffectsAreUnchanged() async throws {
        let plain = try pixels(try await makeRenderer())
        var faded = Self.invert
        faded.manifest = Self.manifest("faded", strengthKey: "amount", [.float("amount", "Amount", default: 0, range: 0...1, help: "")])
        var off = Self.shift
        off.manifest.id = "off"
        off.manifest.enabledByDefault = false
        let renderer = try await makeRenderer([faded, off, Self.invert])
        renderer.effects = ChartEffects.standard.adding([Self.invert.manifest])
        #expect(try pixels(renderer) != plain) // invert is on
        renderer.effects.setEnabled(false, "invert")
        #expect(try pixels(renderer) == plain)
        renderer.effects = ChartEffects.standard.adding([Self.invert.manifest, faded.manifest])
        renderer.effects.setEnabled(false, "invert")
        renderer.effects.set(.float(0.5), "faded", "amount")
        #expect(try pixels(renderer) != plain)
        renderer.shaders = []
        #expect(try pixels(renderer) == plain)
    }

    @Test func rendererWithoutShadersCreatesNothing() async throws {
        let renderer = try await makeRenderer()
        _ = try pixels(renderer)
        #expect(renderer.core.shaderPasses == nil)
    }

    @Test func texturesFollowTheSizeAndAreReleased() async throws {
        let blur = ChartShader(manifest: Self.manifest("blur"), source: "float4 effect(float4 c, ChartInput in, Params p, ChartFrame f) { return f.blurred(in.uv, 8.0); }", reads: .frame)
        let renderer = try await makeRenderer([Self.shift, blur, Self.invert])
        for (w, h) in [(320, 200), (321, 199), (1, 1), (2, 900), (3, 1), (640, 400), (320, 200)] {
            let image = try pixels(renderer, width: w, height: h)
            #expect(try image == pixels(try await makeRenderer([Self.shift, blur, Self.invert]), width: w, height: h), "\(w)x\(h)")
        }
        let passes = try #require(renderer.core.shaderPasses)
        #expect(passes.isHoldingTextures)
        renderer.effects = ChartEffects.standard.adding([Self.shift.manifest, blur.manifest])
        renderer.effects.setEnabled(false, "shift")
        renderer.effects.setEnabled(false, "blur")
        _ = renderer.snapshot(width: 320, height: 200)
        #expect(!passes.isHoldingTextures) // only the pixel effect is left
        _ = renderer.snapshot(width: 320, height: 200)
        #expect(passes.retiredCount == 0)
        renderer.effects.setEnabled(true, "blur")
        _ = renderer.snapshot(width: 320, height: 200)
        #expect(passes.isHoldingTextures)
        renderer.shaders = []
        _ = renderer.snapshot(width: 320, height: 200)
        #expect(!passes.isHoldingTextures) // nothing is left
    }

    /// Metal 4 command buffers retain nothing, so what a frame uses must outlive it on the GPU.
    @Test func resourcesOutliveTheFramesThatUseThem() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let passes = try #require(ChartShaderPasses(device: device, slots: 2))
        func texture(_ width: Int) throws -> any MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: 32, mipmapped: false)
            d.usage = .renderTarget
            return try #require(device.makeTexture(descriptor: d))
        }
        let input = ChartShaderInput(size: [64, 32], scale: 1, time: 0, background: [0, 0, 0, 1], price: nil)
        weak var pipeline: (any MTLRenderPipelineState)?
        weak var frameCopy: (any MTLTexture)?
        try autoreleasepool {
            let compiled = try ChartShaderCompiler.compile(Self.shift, device: device).get()
            pipeline = compiled.effect
            let plan = passes.plan(shaders: [compiled], version: 1, effects: .standard, input: input, output: try texture(64), slot: 0, frame: 1, completed: 0)
            frameCopy = plan?.chartTarget
            ChartShaderCompiler.clearCache()
        }
        // The shader is removed while frame 1 is still running.
        autoreleasepool { _ = passes.plan(shaders: [], version: 2, effects: .standard, input: input, output: try! texture(64), slot: 1, frame: 2, completed: 0) }
        #expect(pipeline != nil && frameCopy != nil)
        autoreleasepool { _ = passes.plan(shaders: [], version: 2, effects: .standard, input: input, output: try! texture(64), slot: 0, frame: 3, completed: 1) }
        #expect(pipeline == nil && frameCopy == nil)
    }

    @Test func missingAndBrokenDataIsSafe() async throws {
        let marker = ChartShader(manifest: Self.manifest("price"), source: """
            float4 effect(float4 color, ChartInput in, Params p) {
                bool ok = all(isfinite(in.lastPrice)) && isfinite(in.change) && abs(in.direction) <= 1.0;
                return float4(ok ? 0.0 : 1.0, distance(in.position, in.lastPrice) < 20.0 ? 1.0 : 0.0, in.direction == 0.0 ? 1.0 : 0.0, 1.0);
            }
            """)
        let renderer = try await makeRenderer([marker, Self.shift])
        renderer.candles = []
        let empty = try pixels(renderer)
        #expect(Array(Self.at(empty, 50, 50).prefix(3)) == [0, 0, 255])
        #expect(ChartRendererTests.count(empty) { _, g, _ in g > 0 } == 0) // no price, so nothing is near it
        let t = Date(timeIntervalSince1970: 0)
        renderer.candles = [ChartCandle(time: t, open: .nan, high: .nan, low: .nan, close: .nan)]
        #expect(Self.at(try pixels(renderer), 50, 50)[0] == 0)
        renderer.candles = ChartRendererTests.candles + [ChartCandle(time: t, open: .infinity, high: .infinity, low: 0, close: .nan)]
        #expect(Self.at(try pixels(renderer), 50, 50)[0] == 0)
        // Panned far away: the price is far outside, not at the edge.
        renderer.candles = ChartRendererTests.candles
        renderer.viewport = ChartViewport(visibleCount: 10, rightEdge: 12)
        let p = try pixels(renderer)
        #expect(ChartRendererTests.count(p) { _, g, _ in g > 0 } == 0)
    }

    // MARK: Registration

    @Test func compilesInTheBackgroundWithoutBlankingTheChart() async throws {
        ChartShaderCompiler.clearCache()
        let plain = try pixels(try await makeRenderer())
        let renderer = try await makeRenderer()
        renderer.shaders = [Self.invert]
        #expect(renderer.shaderStatus.map(\.state) == [.compiling])
        #expect(try pixels(renderer) == plain) // still compiling: the chart without the effect
        await renderer.prepareShaders()
        #expect(renderer.shaderStatus.map(\.state) == [.ready])
        #expect(try pixels(renderer) != plain)
        // Another chart with the same shader starts with it.
        let second = ChartRenderer()
        second.shaders = [Self.invert]
        #expect(second.shaderStatus.map(\.state) == [.ready])
    }

    @Test func editingKeepsTheOldVersionUntilTheNewOneIsReady() async throws {
        ChartShaderCompiler.clearCache()
        func fill(_ value: String) -> ChartShader {
            ChartShader(manifest: Self.manifest("fill"), source: "float4 effect(float4 c, ChartInput in, Params p) { return float4(\(value), 0, 0, 1); }")
        }
        let renderer = try await makeRenderer([fill("0.2")])
        for value in ["0.3", "0.4", "0.6"] { renderer.shaders = [fill(value)] } // typing: only the last one matters
        #expect(Self.at(try pixels(renderer), 9, 9)[0] == 51)
        await renderer.prepareShaders()
        #expect(Self.at(try pixels(renderer), 9, 9)[0] == 153)
        #expect(ChartShaderCompiler.cacheCount <= 3) // 0.4 was replaced before its turn, so it was never compiled
        renderer.shaders = [fill("oops")]
        let failed = await renderer.prepareShaders()
        #expect(failed.first?.error?.reason == .compileFailed)
        #expect(Self.at(try pixels(renderer), 9, 9)[0] != 153) // a broken effect isn't drawn
    }

    @Test func failedShaderLeavesTheChartAndTheOtherEffectsAlone() async throws {
        let broken = ChartShader(manifest: Self.manifest("broken"), source: "float4 effect(float4 c, ChartInput in, Params p) { return nope; }")
        let expected = try pixels(try await makeRenderer([Self.invert]))
        let renderer = try await makeRenderer()
        renderer.shaders = [broken, Self.invert]
        let status = await renderer.prepareShaders()
        #expect(status[0].error != nil && status[1].state == .ready)
        #expect(try pixels(renderer) == expected)
    }

    @Test func firstOfTwoShadersWithOneIDWins() async throws {
        var twin = Self.shift
        twin.manifest.id = "invert"
        let expected = try pixels(try await makeRenderer([Self.invert]))
        let renderer = try await makeRenderer()
        renderer.shaders = [Self.invert, twin]
        let status = await renderer.prepareShaders()
        #expect(status[0].state == .ready)
        #expect(status[1].error?.reason == .duplicateID)
        #expect(Set(status.map(\.id)).count == 2)
        #expect(try pixels(renderer) == expected)
        // Alone, the second one is fine.
        renderer.shaders = [twin]
        #expect(await renderer.prepareShaders().map(\.state) == [.ready])
    }

    @Test func builtInIDsAndBadManifestsAreRejected() async throws {
        let source = Self.invert.source
        let glow = ChartShader(manifest: Self.manifest("glow"), source: source)
        let twice = ChartShader(manifest: Self.manifest("twice", [.toggle("a", "A", default: true, help: ""), .toggle("a", "A", default: true, help: "")]), source: source)
        let key = ChartShader(manifest: Self.manifest("key", [.toggle("x; } struct Q {", "A", default: true, help: "")]), source: source)
        let range = ChartShader(manifest: Self.manifest("range", [
            EffectParameter(key: "r", name: "R", kind: .float, defaultValue: .float(0), min: 1, max: 0, help: "")]), source: source)
        let kind = ChartShader(manifest: Self.manifest("kind", [
            EffectParameter(key: "r", name: "R", kind: .toggle, defaultValue: .float(0), help: "")]), source: source)
        let strength = ChartShader(manifest: Self.manifest("strength", strengthKey: "missing"), source: source)
        let renderer = try await makeRenderer()
        renderer.shaders = [glow, twice, key, range, kind, strength]
        let reasons = renderer.shaderStatus.map { $0.error?.reason }
        #expect(reasons == [.reservedID] + Array(repeating: .invalidManifest, count: 5))
        #expect(renderer.snapshot(width: 100, height: 60) != nil)
    }

    @Test func statusChangesAreReported() async throws {
        ChartShaderCompiler.clearCache()
        let renderer = try await makeRenderer()
        var seen: [[ChartShaderStatus.State]] = []
        renderer.onShaderStatusChange = { seen.append($0.map(\.state)) }
        renderer.shaders = [Self.invert]
        #expect(seen.isEmpty) // never during the assignment, which SwiftUI does inside a view update
        await renderer.prepareShaders()
        for _ in 0..<100 where seen.last != [.ready] { try await Task.sleep(for: .milliseconds(10)) }
        #expect(seen.last == [.ready])
        let count = seen.count
        renderer.shaders = [Self.invert]
        try await Task.sleep(for: .milliseconds(30))
        #expect(seen.count == count) // setting the same list again does nothing
    }

    @Test func chartViewContentPassesShadersOn() async throws {
        let renderer = ChartRenderer()
        var content = ChartContent(candles: ChartRendererTests.candles, series: .candles, effects: .standard, style: ChartStyle())
        content.shaders = [Self.invert]
        content.apply(to: renderer, viewport: ChartViewport())
        #expect(renderer.shaders == [Self.invert])
    }

    @Test func cacheIsBounded() async throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        ChartShaderCompiler.clearCache()
        for i in 0..<(ChartShaderCompiler.cacheLimit + 3) {
            let shader = ChartShader(manifest: Self.manifest("n"), source: "float4 effect(float4 c, ChartInput in, Params p) { return c * \(i).0; }")
            guard case .success = ChartShaderCompiler.compile(shader, device: device) else { Issue.record("compile"); return }
        }
        #expect(ChartShaderCompiler.cacheCount == ChartShaderCompiler.cacheLimit)
    }

    // MARK: Sources that work against the engine

    #if os(macOS)
    /// Metal aborts the process when a pipeline gets a function it can't use, so a child process compiles these.
    @Test func hostileSourcesNeverAbort() async {
        await #expect(processExitsWith: .success) {
            let device = try #require(MTLCreateSystemDefaultDevice())
            let effect = "float4 effect(float4 c, ChartInput in, Params p) { return 1.0 - c; }"
            let blurred = "float4 effect(float4 c, ChartInput in, Params p, ChartFrame f) { return f.blurred(in.uv, 8.0); }"
            let constant = "constant float k [[function_constant(0)]];\n"
            let sources: [(source: String, reads: ChartShader.Input, says: String?)] = [
                (constant + "float4 effect(float4 c, ChartInput in, Params p) { return c * k; }", .pixel, "function constants"),
                (constant + "float4 prefilter(float4 c, ChartInput in, Params p) { return c * k; }\n" + blurred, .frame, "function constants"),
                (constant + effect, .pixel, nil), // declared but not used
                (effect + "\n\0", .pixel, "line 2"),
                ("\0" + effect, .pixel, "line 1"),
                ("#define dechart_vertex x\n" + effect, .pixel, nil),
                ("#define vertex static\n" + effect, .pixel, nil),
                ("#def\\\nine dechart_ver\\\ntex x\n" + effect, .pixel, nil),
                ("#define J(a, b) a##b\n#define dechart_vertex J(foo, bar)\n" + effect, .pixel, nil),
                ("#define dechart_halve x\n" + blurred, .frame, nil),
                ("#define kernel static\n" + blurred, .frame, nil),
            ]
            for (source, reads, message) in sources {
                let shader = ChartShader(manifest: EffectManifest(id: "x", name: "X", summary: "", parameters: []), source: source, reads: reads)
                for backend in [ChartShaderBackend.tile, .texture] {
                    switch ChartShaderCompiler.compile(shader, device: device, backend: backend) {
                    case .success: #expect(message == nil, "\(source)")
                    case .failure(let error):
                        #expect(error.reason == .compileFailed)
                        #expect(message.map { error.description.contains($0) } == true, "\(source): \(error)")
                    }
                }
            }
        }
    }
    #endif

    /// A macro of the source ends where the source does: it can't replace the engine's part, which would draw something else.
    @Test func macrosStayInTheUsersSource() async throws {
        let gain = [EffectParameter.float("gain", "Gain", default: 0.5, range: 0...1, help: "")]
        for reads in [ChartShader.Input.pixel, .frame] {
            let frame = reads == .frame
            let effect = """
                float4 prefilter(float4 color, ChartInput in, Params p) { return color * p.gain; }
                float4 effect(float4 color, ChartInput in, Params p\(frame ? ", ChartFrame frame" : "")) {
                    return float4(1.0 - \(frame ? "frame.blurred(in.uv, 6.0)" : "color").rgb * p.gain, 1.0);
                }
                """
            let plain = try pixels(try await makeRenderer([ChartShader(manifest: Self.manifest("m", gain), source: effect, reads: reads)]))
            for macro in ["dechart_effect x", "dechart_prefilter x", "dechart_input(a, b) ChartInput()", "fragment static", "constant static constant",
                          "return return 0.0 *", "scale 2.0", "v 3", "u 2", "static", "gain x", "time x", "sum 0"] {
                let shader = ChartShader(manifest: Self.manifest("m", gain), source: effect + "\n#define \(macro)", reads: reads)
                #expect(try pixels(try await makeRenderer([shader])) == plain, "\(macro) \(reads)")
            }
        }
    }

    /// The last line of defense, whatever the source did to its library.
    @Test func entryPointsAreCheckedBeforeMetalSeesThem() throws {
        let library = try #require(MTLCreateSystemDefaultDevice()).makeLibrary(source: """
            constant float k [[function_constant(0)]];
            fragment float4 plain() { return 0.0; }
            fragment float4 special() { return k; }
            """, options: nil)
        #expect(try ChartShaderCompiler.entryPoint("plain", .fragment, in: library).name == "plain")
        for (name, type) in [("gone", MTLFunctionType.fragment), ("plain", .vertex), ("special", .fragment)] {
            #expect(throws: ChartShaderCompiler.EntryPointError.self) { try ChartShaderCompiler.entryPoint(name, type, in: library) }
        }
    }

    /// `discard_fragment()` leaves the color that was there, in every pass; in a prefilter it adds no light.
    @Test func discardedPixelsKeepTheirColor() async throws {
        let plain = try pixels(try await makeRenderer())
        for reads in [ChartShader.Input.pixel, .frame] {
            let half = ChartShader(manifest: Self.manifest("half"), source: """
                float4 effect(float4 color, ChartInput in, Params p\(reads == .frame ? ", ChartFrame frame" : "")) {
                    if (in.uv.x < 0.5) discard_fragment();
                    return float4(1.0, 0.0, 0.0, 1.0);
                }
                """, reads: reads)
            for chain in [[half], [Self.shift, half], [half, Self.shift]] {
                let before = chain[0] == Self.shift ? Self.shifted(plain, by: 10) : plain
                var expected = before
                for y in 0..<Self.height { for x in (Self.width / 2)..<Self.width {
                    expected.replaceSubrange((y * Self.width + x) * 4..<(y * Self.width + x) * 4 + 4, with: [255, 0, 0, 255])
                } }
                if chain.last == Self.shift { expected = Self.shifted(expected, by: 10) }
                #expect(try pixels(try await makeRenderer(chain)) == expected, "\(reads) \(chain.map(\.id))")
            }
        }
        func bloom(_ dark: String) -> ChartShader {
            ChartShader(manifest: Self.manifest("bloom"), source: """
                float4 prefilter(float4 color, ChartInput in, Params p) { if (in.uv.x < 0.5) \(dark); return in.uv.x < 0.5 ? float4(0.0) : color; }
                float4 effect(float4 color, ChartInput in, Params p, ChartFrame frame) { return frame.blurred(in.uv, 12.0); }
                """, reads: .frame)
        }
        let dark = try pixels(try await makeRenderer([bloom("color = 0.0")]))
        let renderer = try await makeRenderer([bloom("return 1.0")]) // leaves light behind in the soft copy
        _ = try pixels(renderer)
        renderer.shaders = [bloom("discard_fragment()")]
        await renderer.prepareShaders()
        #expect(try pixels(renderer) == dark)
    }

    // MARK: Messages

    private func error(_ source: String, reads: ChartShader.Input = .pixel, parameters: [EffectParameter] = []) async throws -> ChartShaderError {
        let renderer = ChartRenderer()
        renderer.shaders = [ChartShader(manifest: Self.manifest("mine", parameters), source: source, reads: reads)]
        return try #require(await renderer.prepareShaders().first?.error)
    }

    @Test func errorsPointIntoTheUsersSource() async throws {
        let undeclared = try await error("""
            #include <metal_stdlib>
            using namespace metal;
            float4 effect(float4 color, ChartInput in, Params p) {
                float k = 1.0;
                return color * k * sparkle;
            }
            """, parameters: [.float("a", "A", default: 0, range: 0...1, help: ""), .float("b", "B", default: 0, range: 0...1, help: "")])
        #expect(undeclared.diagnostics.map(\.line) == [5])
        #expect(undeclared.description.contains("Mine") && undeclared.description.contains("line 5") && undeclared.description.contains("sparkle"))
        #expect(undeclared.localizedDescription == undeclared.description)

        let missing = try await error("float4 efect(float4 color, ChartInput in, Params p) { return color; }")
        #expect(missing.description.contains("must define: float4 effect(float4 color, ChartInput in, Params p)"))
        let signature = try await error("\nfloat4 effect(float4 color) { return color; }", reads: .frame)
        #expect(signature.diagnostics.first?.line == 2 && signature.description.contains("ChartFrame frame)"))
        let open = try await error("float4 effect(float4 color, ChartInput in, Params p) {\n    return color;\n")
        #expect(open.diagnostics.map(\.line) == [1] && open.description.contains("never closed"))
        let frame = try await error("float4 effect(float4 color, ChartInput in, Params p, ChartFrame frame) { return color; }")
        #expect(frame.description.contains("reads: .frame"))
        let key = try await error("float4 effect(float4 color, ChartInput in, Params p) { return color; }",
                                  parameters: [.toggle("ok", "", default: true, help: ""), .toggle("float", "", default: true, help: "")])
        #expect(key.description.contains("\"float\" can't be used"))
        let prefilter = try await error("float4 prefilter(float4 c) { return c; }\nfloat4 effect(float4 c, ChartInput in, Params p, ChartFrame f) { return f.blurred(in.uv, 4.0); }", reads: .frame)
        #expect(prefilter.description.contains("prefilter must be"))
    }

    @Test func shadersLoadFromAFile() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).metal")
        try Self.invert.source.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(try ChartShader(manifest: Self.invert.manifest, contentsOf: url) == Self.invert)
        #expect(throws: (any Error).self) { try ChartShader(manifest: Self.invert.manifest, contentsOf: url.appendingPathExtension("no")) }
    }

    // MARK: Other render paths

    /// Draws to real drawables, whose textures can't be sampled, with frames overlapping on the GPU.
    @Test func drawsToAMetalLayer() async throws {
        let renderer = try await makeRenderer([Self.invert, Self.shift])
        let layer = CAMetalLayer()
        layer.drawableSize = CGSize(width: 400, height: 240)
        renderer.core.configure(layer: layer)
        var drawn = 0
        for i in 0..<12 {
            if i == 6 { layer.drawableSize = CGSize(width: 500, height: 300) }
            if i == 9 { renderer.shaders = [] } // pipelines and textures of frames in flight must stay alive
            guard let drawable = layer.nextDrawable() else { continue }
            renderer.core.renderToDrawable(drawable, startedAt: CACurrentMediaTime(), waitEnded: CACurrentMediaTime())
            drawn += 1
        }
        #expect(drawn == 12)
        #expect(renderer.snapshot(width: 100, height: 100) != nil)
    }

    #if DEBUG
    private static func run(_ commandBuffer: any MTLCommandBuffer) {
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
    }

    /// The simulator's path (classic queue, MSL 3.2, no reading of render targets) gives the same pixels.
    @Test func texturePathMatchesTileMemory() async throws {
        let blur = ChartShader(manifest: Self.manifest("bloom", [.float("k", "K", default: 0.8, range: 0...2, help: "")]), source: """
            float4 prefilter(float4 color, ChartInput in, Params p) { return color * smoothstep(0.3, 0.6, max(color.r, color.g)); }
            float4 effect(float4 color, ChartInput in, Params p, ChartFrame frame) {
                return float4(color.rgb + p.k * frame.blurred(in.uv, 24.0).rgb, 1.0);
            }
            """, reads: .frame)
        let half = ChartShader(manifest: Self.manifest("half"), source: """
            float4 effect(float4 color, ChartInput in, Params p) { if (in.uv.x < 0.5) discard_fragment(); return color.bgra; }
            """)
        // After another blur, whose light is still in the soft copy.
        let dim = ChartShader(manifest: Self.manifest("dim"), source: """
            float4 prefilter(float4 color, ChartInput in, Params p) { if (in.uv.x < 0.5) discard_fragment(); return color * 0.5; }
            float4 effect(float4 color, ChartInput in, Params p, ChartFrame frame) {
                float4 light = frame.blurred(in.uv, 12.0);
                return float4(color.rgb * 0.5 + light.rgb * 0.3 + light.a * 0.2, 1.0);
            }
            """, reads: .frame)
        let shaders = [Self.invert, Self.shift, blur, dim, half, { var s = Self.invert; s.manifest.id = "again"; return s }()]
        let tile = try pixels(try await makeRenderer(shaders))

        let device = try #require(MTLCreateSystemDefaultDevice())
        let compiled = try shaders.map { try ChartShaderCompiler.compile($0, device: device, backend: .texture).get() }
        let passes = try #require(ChartShaderPasses(device: device, backend: .texture, slots: 1))
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: Self.width, height: Self.height, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .shared
        let chart = try #require(device.makeTexture(descriptor: d)), output = try #require(device.makeTexture(descriptor: d))
        let region = MTLRegionMake2D(0, 0, Self.width, Self.height)
        func swapped(_ p: [UInt8]) -> [UInt8] { var q = p; for i in stride(from: 0, to: p.count, by: 4) { q.swapAt(i, i + 2) }; return q }
        chart.replace(region: region, mipmapLevel: 0, withBytes: swapped(try pixels(try await makeRenderer())), bytesPerRow: Self.width * 4)

        let input = ChartShaderInput(size: SIMD2(Float(Self.width), Float(Self.height)), scale: 2, time: 0, background: [0, 0, 0, 1], price: nil)
        let plan = try #require(passes.plan(shaders: compiled, version: 1, effects: .standard, input: input, output: output, slot: 0, frame: 1, completed: 0))
        #expect(plan.passes.count == 7 && plan.passes[0].isEmpty)
        let commandBuffer = try #require(device.makeCommandQueue()?.makeCommandBuffer())
        let blit = try #require(commandBuffer.makeBlitCommandEncoder())
        blit.copy(from: chart, to: plan.chartTarget)
        blit.endEncoding()
        passes.encodeRemainingPasses(plan, commandBuffer: commandBuffer)
        Self.run(commandBuffer)
        #expect(commandBuffer.error == nil)
        var bytes = [UInt8](repeating: 0, count: Self.width * Self.height * 4)
        output.getBytes(&bytes, bytesPerRow: Self.width * 4, from: region, mipmapLevel: 0)
        #expect(Self.maxDifference(swapped(bytes), tile) <= 1)
        #expect(tile != (try pixels(try await makeRenderer())))
    }
    #endif
}

@Suite struct ChartShaderPresetTests {
    static let sparkle = EffectManifest(id: "sparkle", name: "Sparkle", summary: "Custom", enabledByDefault: false, strengthKey: "amount", parameters: [
        .float("amount", "Amount", default: 0.5, range: 0...1, help: "How much."),
        .color("tint", "Tint", default: [1, 0.5, 0, 1], help: ""),
        .toggle("wide", "Wide", default: false, help: ""),
    ])

    private func effects() -> ChartEffects {
        var effects = ChartPreset.neon.effects.adding([Self.sparkle])
        effects.setEnabled(true, "sparkle")
        effects.set(.float(0.9), "sparkle", "amount")
        return effects
    }

    @Test func customEffectsRoundTrip() throws {
        let preset = ChartPreset(name: "Mine", series: .line, effects: effects())
        let data = try preset.jsonData()
        let loaded = try ChartPreset(jsonData: data)
        #expect(loaded == preset)
        #expect(loaded.effects.manifests.last == Self.sparkle)
        #expect(loaded.effects.isEnabled("sparkle") && loaded.effects.float("sparkle", "amount") == 0.9)
        #expect(loaded.version == 1)
    }

    @Test func presetsWithoutCustomEffectsKeepTheirFormat() throws {
        for preset in ChartPreset.builtIn {
            let object = try #require(try JSONSerialization.jsonObject(with: preset.jsonData()) as? [String: Any])
            #expect(Set(object.keys).isSubset(of: ["format", "version", "name", "series", "effects"]))
        }
    }

    /// What engine 0.x before this feature decodes: unknown keys and effects are skipped.
    @Test func olderEnginesCanReadTheFile() throws {
        struct OldPreset: Decodable { var format: String; var version: Int; var name: String; var series: ChartSeries?; var effects: ChartEffects }
        let old = try JSONDecoder().decode(OldPreset.self, from: ChartPreset(name: "Mine", effects: effects()).jsonData())
        #expect(old.version == 1 && old.effects == ChartPreset.neon.effects)
    }

    @Test func theAppsManifestWinsOverTheFile() throws {
        let data = try ChartPreset(name: "Mine", effects: effects()).jsonData()
        var narrow = Self.sparkle
        narrow.parameters[0].max = 0.6
        #expect(try ChartPreset(jsonData: data, manifests: [narrow]).effects.float("sparkle", "amount") == 0.6)
        // Values survive in a file that names an effect without defining it, when the app knows it.
        let bare = #"{"format":"dechart.preset","version":1,"name":"B","effects":[{"id":"sparkle","enabled":true,"values":{"amount":0.7}}]}"#
        #expect(try ChartPreset(jsonData: Data(bare.utf8), manifests: [Self.sparkle]).effects.float("sparkle", "amount") == 0.7)
        #expect(try ChartPreset(jsonData: Data(bare.utf8)).effects["sparkle"] == nil)
    }

    private func json(manifests: String) -> Data {
        Data(#"{"format":"dechart.preset","version":1,"name":"M","effects":[{"id":"glow","enabled":true,"values":{"radius":50}}],"manifests":[\#(manifests)]}"#.utf8)
    }

    @Test func filesCannotRedefineBuiltInEffects() throws {
        let fake = #"{"id":"glow","name":"G","summary":"","toggleable":true,"enabledByDefault":true,"parameters":[]}"#
        let loaded = try ChartPreset(jsonData: json(manifests: fake))
        #expect(loaded.effects.manifests == EffectLibrary.builtIn && loaded.effects.float("glow", "radius") == 50)
        #expect(ChartEffects.standard.adding([EffectManifest(id: "glow", name: "G", summary: "", parameters: [])]) == .standard)
    }

    /// These would crash an editor (a slider with a reversed range, rows with one id) if they got through.
    @Test func brokenManifestsInFilesThrow() throws {
        let p = #"{"key":"a","name":"A","kind":"float","defaultValue":0.5,"min":0,"max":1,"help":""}"#
        func manifest(_ parameters: String) -> String {
            #"{"id":"x","name":"X","summary":"","toggleable":true,"enabledByDefault":true,"parameters":[\#(parameters)]}"#
        }
        _ = try ChartPreset(jsonData: json(manifests: manifest(p)))
        for bad in ["\(p),\(p)", p.replacingOccurrences(of: #""min":0"#, with: #""min":3"#), p.replacingOccurrences(of: #","min":0,"max":1"#, with: "")] {
            #expect(throws: DecodingError.self) { try ChartPreset(jsonData: json(manifests: manifest(bad))) }
        }
    }

    /// Shader code in a file has no way in: nothing keeps it and a renderer draws nothing for it.
    @MainActor @Test func presetsNeverCarryCode() async throws {
        let shader = ChartShader(manifest: Self.sparkle, source: "float4 effect(float4 c, ChartInput in, Params p) { return 0.0; } // SECRET")
        let renderer = ChartRenderer()
        renderer.candles = ChartRendererTests.candles
        renderer.shaders = [shader]
        renderer.effects = effects()
        let saved = String(decoding: try ChartPreset(name: "S", effects: renderer.effects).jsonData(), as: UTF8.self)
        #expect(!saved.contains("SECRET") && !saved.contains("effect("))

        let hostile = saved.replacingOccurrences(of: #""name" : "Sparkle","#, with: #""name" : "Sparkle", "source" : "float4 effect(float4 c, ChartInput in, Params p) { return 0.0; }","#)
        #expect(hostile != saved)
        let loaded = try ChartPreset(jsonData: Data(hostile.utf8))
        let fresh = ChartRenderer()
        fresh.candles = ChartRendererTests.candles
        fresh.effects = ChartPreset.neon.effects
        let before = try ChartRendererTests.pixels(#require(fresh.snapshot(width: 200, height: 100)))
        fresh.effects = loaded.effects
        await fresh.prepareShaders()
        #expect(fresh.shaders.isEmpty)
        #expect(try ChartRendererTests.pixels(#require(fresh.snapshot(width: 200, height: 100))) == before)
        #expect(!String(decoding: try loaded.jsonData(), as: UTF8.self).contains("effect("))
    }

    @Test func findsFunctionNamesOutsideComments() {
        let names = ChartShaderProgram.functionNames(in: "a(b) // c(1)\n/* d(2) **/ x.blurred (uv); e /* f */ (3); g h(4) i() + (j)")
        #expect(names == ["a", "blurred", "e", "h", "i"])
        #expect(ChartShaderProgram.functionNames(in: "/* open x(1)").isEmpty && ChartShaderProgram.functionNames(in: "f(").contains("f"))
    }

    @Test func duplicateManifestsAndKeysAreSafe() {
        var second = Self.sparkle
        second.name = "Second"
        let effects = ChartEffects(states: [], manifests: EffectLibrary.builtIn + [Self.sparkle, second])
        #expect(effects.manifests.filter { $0.id == "sparkle" }.map(\.name) == ["Sparkle"])
        #expect(effects.states.filter { $0.id == "sparkle" }.count == 1)
        var twice = Self.sparkle
        twice.parameters += twice.parameters
        #expect(EffectState(manifest: twice).values.count == 3)
    }

    @Test func addingKeepsValues() {
        var e = ChartEffects.standard
        e.set(.float(33), "glow", "radius")
        e = e.adding([Self.sparkle])
        #expect(e.float("glow", "radius") == 33 && !e.isEnabled("sparkle") && e.float("sparkle", "amount") == 0.5)
        e.set(.float(0.8), "sparkle", "amount")
        #expect(e.adding([Self.sparkle]) == e)
        #expect(ChartEffects.standard.adding([]) == .standard)
    }

    @Test func blendingFadesAnEffectOnlyOneSideKnows() {
        // On by default, so it would show at full strength on the side that doesn't know it.
        var sparkle = Self.sparkle
        sparkle.enabledByDefault = true
        var on = ChartPreset.neon.effects.adding([sparkle])
        on.set(.float(0.9), "sparkle", "amount")
        let without = ChartPreset.neon.effects
        for t: Float in [0.25, 0.75] {
            #expect(abs(ChartEffects.interpolate(without, on, t).float("sparkle", "amount") - 0.9 * t) < 1e-5)
            #expect(abs(ChartEffects.interpolate(on, without, t).float("sparkle", "amount") - 0.9 * (1 - t)) < 1e-5)
            #expect(ChartEffects.interpolate(on, without, t).isEnabled("sparkle"))
        }
        #expect(ChartEffects.interpolate(on, without, 1).float("sparkle", "amount") == 0)
    }

    /// Without a strength there is nothing to fade, so the effect switches halfway, as documented, and ends up off.
    @Test func blendingSwitchesEffectsWithoutStrengthAtTheMidpoint() {
        var plain = Self.sparkle
        plain.strengthKey = nil
        var on = ChartEffects.standard.adding([plain])
        var off = on
        on.setEnabled(true, "sparkle")
        off.setEnabled(false, "sparkle")
        #expect([0, 0.4, 0.6, 1].map { ChartEffects.interpolate(on, off, $0).isEnabled("sparkle") } == [true, true, false, false])
        #expect([0, 0.4, 0.6, 1].map { ChartEffects.interpolate(off, on, $0).isEnabled("sparkle") } == [false, false, true, true])
    }
}
