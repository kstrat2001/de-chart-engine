import Foundation
import Metal
import os

/// How effects read the chart.
enum ChartShaderBackend: Hashable {
    /// Metal 4: pixel effects read the frame's color from tile memory.
    case tile
    /// Classic Metal, for the iOS Simulator, which can't read render targets: every effect samples a texture.
    case texture

    static var current: ChartShaderBackend {
        #if targetEnvironment(simulator)
        .texture
        #else
        .tile
        #endif
    }
}

/// A shader whose pipelines are built.
struct CompiledChartShader: @unchecked Sendable {
    var shader: ChartShader
    var program: ChartShaderProgram
    var effect: any MTLRenderPipelineState
    /// Only for effects that blur.
    var blur: ChartShaderBlur?
    /// Only for effects that discard pixels in a pass of their own: draws the picture they leave there.
    var copy: (any MTLRenderPipelineState)?
}

/// Pipelines that fill the soft copy of the chart: its first level, then each level from the one before.
struct ChartShaderBlur: @unchecked Sendable {
    var prefilter: any MTLRenderPipelineState
    var halve: any MTLComputePipelineState
}

/// The complete Metal source for a `ChartShader`: engine declarations, the user's function, and entry points.
struct ChartShaderProgram: Sendable, Equatable {
    var source: String
    /// The function calls `frame.blurred`, so it needs the soft copy of the chart.
    var usesBlur: Bool
    /// The source mentions `discard_fragment`, so its passes can't count on every pixel being written.
    var discards: Bool
    /// The effect discards pixels in a pass of its own, which starts empty.
    var needsCopy: Bool

    // Names given to the compiler with #line, so its messages say which part they are about.
    static let userFile = "effect"
    static let parameterFile = "parameter"

    init(_ shader: ChartShader, backend: ChartShaderBackend) {
        let readsFrame = shader.input == .frame
        let functions = readsFrame ? Self.functionNames(in: shader.source) : []
        usesBlur = functions.contains("blurred")
        let hasPrefilter = usesBlur && functions.contains("prefilter")
        discards = shader.source.contains("discard_fragment")
        needsCopy = discards && (readsFrame || backend == .texture)

        let members = shader.manifest.parameters.map { "\(Self.metalType($0.kind)) \($0.key);" }
        let assignments = shader.manifest.parameters.enumerated().map { i, p in
            switch p.kind {
            case .float: "p.\(p.key) = v[\(i)].x;"
            case .toggle: "p.\(p.key) = v[\(i)].x > 0.5;"
            case .color: "p.\(p.key) = v[\(i)];"
            }
        }
        var parts = [Self.declarations]
        if readsFrame { parts.append(Self.frameDeclarations(blur: usesBlur)) }
        // One parameter per line, so a compiler message about line n is about parameter n.
        parts += ["struct Params {", "#line 1 \"\(Self.parameterFile)\""] + members + ["};"]
        parts += ["#line 1 \"\(Self.userFile)\"", shader.source, "", "#line 1 \"engine\""]
        // The source's macros end here, or they could rename or rewrite the engine's functions.
        parts += [Self.undefineEngineWords] + shader.manifest.parameters.map { "#undef \($0.key)" }
        parts += [Self.entryDeclarations, Self.parametersEntry(assignments)]
        switch (shader.input, backend) {
        case (.pixel, .tile): parts.append(Self.tileEntry)
        case (.pixel, .texture): parts.append(Self.textureEntry)
        case (.frame, _): parts.append(Self.frameEntry(blur: usesBlur))
        }
        if usesBlur { parts.append(Self.prefilterEntry(call: hasPrefilter)) }
        if needsCopy { parts.append(Self.copyEntry) }
        source = parts.joined(separator: "\n") + "\n"
    }

    /// Parameter values as the generated code reads them: one float4 each, so there is no layout to match.
    static func pack(_ manifest: EffectManifest, _ values: [String: EffectValue]?) -> [SIMD4<Float>] {
        manifest.parameters.map { parameter in
            switch parameter.sanitized(values?[parameter.key]) {
            case .float(let v): SIMD4(v, 0, 0, 0)
            case .toggle(let v): SIMD4(v ? 1 : 0, 0, 0, 0)
            case .color(let v): v
            }
        }
    }

    private static func metalType(_ kind: EffectParameter.Kind) -> String {
        switch kind {
        case .float: "float"
        case .toggle: "bool"
        case .color: "float4"
        }
    }

    /// Names followed by "(", outside comments. A plain scan, because it runs on the main thread.
    static func functionNames(in source: String) -> Set<String> {
        var names: Set<String> = []
        var word: [UInt8] = []
        var afterWord = false
        let bytes = Array(source.utf8)
        var i = 0
        while i < bytes.count {
            let c = bytes[i], next = i + 1 < bytes.count ? bytes[i + 1] : 0
            if c == UInt8(ascii: "/"), next == UInt8(ascii: "/") {
                while i < bytes.count, bytes[i] != UInt8(ascii: "\n") { i += 1 }
                afterWord = true
                continue
            }
            if c == UInt8(ascii: "/"), next == UInt8(ascii: "*") {
                i += 2
                while i + 1 < bytes.count, !(bytes[i] == UInt8(ascii: "*") && bytes[i + 1] == UInt8(ascii: "/")) { i += 1 }
                i += 2
                afterWord = true
                continue
            }
            switch c {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "_"):
                if afterWord { word = []; afterWord = false }
                word.append(c)
            case UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\n"), UInt8(ascii: "\r"):
                afterWord = true
            default:
                if c == UInt8(ascii: "("), !word.isEmpty { names.insert(String(decoding: word, as: UTF8.self)) }
                word = []
                afterWord = false
            }
            i += 1
        }
        return names
    }

    // MARK: Metal source

    /// Must match ChartShaderInput.packed.
    private static let declarations = """
        #include <metal_stdlib>
        using namespace metal;
        struct ChartInput {
            float2 uv;
            float2 position;
            float2 size;
            float scale;
            float time;
            float2 lastPrice;
            float direction;
            float change;
            float4 background;
        };
        """

    private static func frameDeclarations(blur: Bool) -> String {
        let bicubic = """
            // B-spline filtering in four bilinear reads: a small mip level magnified without visible texels.
            static inline float4 dechart_bicubic(texture2d<float> t, float2 uv, float level_) {
                constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::nearest);
                float2 size = float2(t.get_width(uint(level_)), t.get_height(uint(level_)));
                float2 p = uv * size - 0.5;
                float2 f = fract(p);
                p -= f;
                float2 f2 = f * f, f3 = f2 * f;
                float2 w0 = (1.0 - 3.0 * f + 3.0 * f2 - f3) / 6.0;
                float2 w1 = (4.0 - 6.0 * f2 + 3.0 * f3) / 6.0;
                float2 w3 = f3 / 6.0;
                float2 g0 = w0 + w1, g1 = 1.0 - g0;
                float2 a = (p + 0.5 - 1.0 + w1 / g0) / size;
                float2 b = (p + 0.5 + 1.0 + w3 / g1) / size;
                return g0.y * (g0.x * t.sample(s, a, level(level_)) + g1.x * t.sample(s, float2(b.x, a.y), level(level_)))
                     + g1.y * (g0.x * t.sample(s, float2(a.x, b.y), level(level_)) + g1.x * t.sample(s, b, level(level_)));
            }
            """
        let blurred = """
                float4 blurred(float2 uv, float radius) const {
                    // Level 0 is half size, so a texel of level n covers 2^(n + 1) pixels.
                    float lod = clamp(log2(max(radius, 2.0)) - 1.0, 0.0, float(dechart_soft.get_num_mip_levels() - 1));
                    float base = floor(lod);
                    float4 fine = dechart_bicubic(dechart_soft, uv, base);
                    return lod > base ? mix(fine, dechart_bicubic(dechart_soft, uv, base + 1.0), lod - base) : fine;
                }
            """
        return (blur ? bicubic + "\n" : "") + """
            struct ChartFrame {
                texture2d<float> dechart_chart;
                texture2d<float> dechart_soft;
                float4 sample(float2 uv) const {
                    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
                    return dechart_chart.sample(s, uv, level(0.0));
                }

            """ + (blur ? blurred + "\n" : "") + "};"
    }

    private static let entryDeclarations = """
        struct DEChartVertexOut { float4 position [[position]]; };
        vertex DEChartVertexOut dechart_vertex(uint vid [[vertex_id]]) {
            float2 uv = float2((vid << 1) & 2, vid & 2);
            return { float4(uv * 2.0 - 1.0, 0.0, 1.0) };
        }
        static inline ChartInput dechart_input(float2 position, constant float4 *u) {
            ChartInput in;
            in.uv = position / u[0].xy;
            in.position = position;
            in.size = u[0].xy;
            in.scale = u[0].z;
            in.time = u[0].w;
            in.lastPrice = u[1].xy;
            in.direction = u[1].z;
            in.change = u[1].w;
            in.background = u[2];
            return in;
        }
        """

    private static func parametersEntry(_ assignments: [String]) -> String {
        (["static inline Params dechart_params(constant float4 *v) {", "    Params p;"] + assignments + ["    return p;", "}"]).joined(separator: "\n")
    }

    /// `#undef` for every word of the engine's part that follows the source.
    private static let undefineEngineWords: String = {
        let engine = [entryDeclarations, parametersEntry(["p.x = v[0].x;"]), tileEntry, textureEntry, frameEntry(blur: true),
                      prefilterEntry(call: true), copyEntry].joined(separator: "\n")
        let words = Set(engine.split { !($0.isLetter || $0.isNumber || $0 == "_") }.filter { !$0.first!.isNumber })
        return words.sorted().map { "#undef \($0)" }.joined(separator: "\n")
    }()

    private static let tileEntry = """
        fragment float4 dechart_effect(DEChartVertexOut in [[stage_in]], float4 color [[color(0)]],
                                       constant float4 *u [[buffer(0)]], constant float4 *v [[buffer(1)]]) {
            return effect(color, dechart_input(in.position.xy, u), dechart_params(v));
        }
        """

    private static let textureEntry = """
        fragment float4 dechart_effect(DEChartVertexOut in [[stage_in]], texture2d<float> chart [[texture(0)]],
                                       constant float4 *u [[buffer(0)]], constant float4 *v [[buffer(1)]]) {
            return effect(chart.read(uint2(in.position.xy)), dechart_input(in.position.xy, u), dechart_params(v));
        }
        """

    private static func frameEntry(blur: Bool) -> String {
        """
        fragment float4 dechart_effect(DEChartVertexOut in [[stage_in]], texture2d<float> chart [[texture(0)]],
                                       texture2d<float> soft [[texture(1)]],
                                       constant float4 *u [[buffer(0)]], constant float4 *v [[buffer(1)]]) {
            ChartFrame frame = { chart, soft };
            return effect(chart.read(uint2(in.position.xy)), dechart_input(in.position.xy, u), dechart_params(v), frame);
        }
        """
    }

    /// Draws the chart as it is, under an effect that leaves some of its pixels alone.
    private static let copyEntry = """
        fragment float4 dechart_copy(DEChartVertexOut in [[stage_in]], texture2d<float> chart [[texture(0)]]) {
            return chart.read(uint2(in.position.xy));
        }
        """

    /// Fills the half-size soft copy. The prefilter runs on each of the four source pixels before they are averaged,
    /// so thin bright lines pass a threshold at full strength.
    private static func prefilterEntry(call: Bool) -> String {
        """
        fragment float4 dechart_prefilter(DEChartVertexOut in [[stage_in]], texture2d<float> chart [[texture(0)]],
                                          constant float4 *u [[buffer(0)]], constant float4 *v [[buffer(1)]]) {
            uint2 last = uint2(chart.get_width(), chart.get_height()) - 1;
            uint2 base = uint2(in.position.xy) * 2;
            float4 sum = 0.0;
            for (uint i = 0; i < 4; ++i) {
                uint2 at = min(base + uint2(i & 1, i >> 1), last);
                float4 color = chart.read(at);
                \(call ? "color = prefilter(color, dechart_input(float2(at) + 0.5, u), dechart_params(v));" : "")
                sum += color;
            }
            return sum * 0.25;
        }
        // Each texel averages 4 x 4 of the level above, which keeps thin moving lines from shimmering.
        // Metal 4's generateMipmaps isn't used: its levels come out shifted by up to half a texel (macOS 26).
        kernel void dechart_halve(texture2d<float> from [[texture(0)]], texture2d<float, access::write> to [[texture(1)]],
                                  uint2 at [[thread_position_in_grid]]) {
            uint2 size = uint2(to.get_width(), to.get_height());
            if (any(at >= size)) return;
            constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
            float2 uv = (float2(at) + 0.5) / float2(size);
            float2 d = 1.0 / float2(from.get_width(), from.get_height());
            to.write(0.25 * (from.sample(s, uv + d * float2(-1.0, -1.0)) + from.sample(s, uv + d * float2(1.0, -1.0))
                           + from.sample(s, uv + d * float2(-1.0, 1.0)) + from.sample(s, uv + d)), at);
        }
        """
    }
}

/// Compiles chart shaders on its own queue and keeps the results, so switching looks or opening a second chart is instant.
enum ChartShaderCompiler {
    private struct Key: Hashable {
        var device: UInt64
        var backend: ChartShaderBackend
        var source: String
    }
    private struct Entry: @unchecked Sendable {
        var effect: any MTLRenderPipelineState
        var blur: ChartShaderBlur?
        var copy: (any MTLRenderPipelineState)?
        var lastUse: UInt64
    }
    private struct Cache: Sendable {
        var entries: [Key: Entry] = [:]
        var clock: UInt64 = 0
    }

    /// Enough for many looks; bounded so an editor that recompiles on every keystroke doesn't grow without end.
    static let cacheLimit = 64
    private static let cache = OSAllocatedUnfairLock(initialState: Cache())
    private static let queue = DispatchQueue(label: "com.darklyenergized.dechart.shaders", qos: .userInitiated)

    static var cacheCount: Int { cache.withLock { $0.entries.count } }
    static func clearCache() { cache.withLock { $0.entries.removeAll() } }

    static func cached(_ shader: ChartShader, device: any MTLDevice, backend: ChartShaderBackend = .current) -> CompiledChartShader? {
        let program = ChartShaderProgram(shader, backend: backend)
        let key = Key(device: device.registryID, backend: backend, source: program.source)
        let entry: Entry? = cache.withLock { cache in
            cache.clock += 1
            cache.entries[key]?.lastUse = cache.clock
            return cache.entries[key]
        }
        return entry.map { CompiledChartShader(shader: shader, program: program, effect: $0.effect, blur: $0.blur, copy: $0.copy) }
    }

    /// Compiles off the calling thread. `isCurrent` is checked first, so superseded edits are skipped (`completion` isn't called).
    static func compile(_ shader: ChartShader, device: any MTLDevice, isCurrent: @escaping @Sendable () -> Bool,
                        completion: @escaping @Sendable (Result<CompiledChartShader, ChartShaderError>) -> Void) {
        queue.async {
            guard isCurrent() else { return }
            completion(compile(shader, device: device))
        }
    }

    static func compile(_ shader: ChartShader, device: any MTLDevice, backend: ChartShaderBackend = .current) -> Result<CompiledChartShader, ChartShaderError> {
        if let hit = cached(shader, device: device, backend: backend) { return .success(hit) }
        let program = ChartShaderProgram(shader, backend: backend)
        func failure(_ diagnostics: [ChartShaderError.Diagnostic]) -> Result<CompiledChartShader, ChartShaderError> {
            .failure(ChartShaderError(effectID: shader.id, effectName: shader.manifest.name, reason: .compileFailed, diagnostics: diagnostics))
        }
        // Metal reads the source up to the first NUL and would compile half of it.
        if let nul = shader.source.utf8.firstIndex(of: 0) {
            let line = shader.source.utf8[..<nul].count { $0 == UInt8(ascii: "\n") } + 1
            return failure([.init(line: line, message: "the source contains a NUL character")])
        }
        let options = MTLCompileOptions()
        options.languageVersion = backend == .tile ? .version4_0 : .version3_2
        options.mathMode = .fast
        let library: any MTLLibrary
        do {
            library = try device.makeLibrary(source: program.source, options: options)
        } catch {
            return failure(diagnostics(from: error.localizedDescription, shader: shader))
        }
        do {
            let chart = ChartRenderCore.pixelFormat
            let formats = backend == .tile ? [chart, ChartRenderCore.layerFormat] : [chart]
            let effect = try pipeline("dechart_effect", label: shader.id, formats: formats, library: library, device: device, backend: backend)
            let blur = program.usesBlur ? ChartShaderBlur(
                prefilter: try pipeline("dechart_prefilter", label: shader.id + " prefilter", formats: [ChartShaderPasses.softFormat],
                                        library: library, device: device, backend: backend),
                halve: try halvePipeline(library: library, device: device, backend: backend)) : nil
            let copy = program.needsCopy
                ? try pipeline("dechart_copy", label: shader.id + " copy", formats: formats, library: library, device: device, backend: backend) : nil
            let key = Key(device: device.registryID, backend: backend, source: program.source)
            let entry = Entry(effect: effect, blur: blur, copy: copy, lastUse: 0)
            cache.withLock { cache in
                cache.clock += 1
                cache.entries[key] = entry
                cache.entries[key]?.lastUse = cache.clock
                if cache.entries.count > cacheLimit, let oldest = cache.entries.min(by: { $0.value.lastUse < $1.value.lastUse })?.key {
                    cache.entries[oldest] = nil
                }
            }
            return .success(CompiledChartShader(shader: shader, program: program, effect: effect, blur: blur, copy: copy))
        } catch {
            return failure([.init(message: error.localizedDescription)])
        }
    }

    /// Why a function of a compiled source can't go into a pipeline.
    enum EntryPointError: LocalizedError {
        case missing(String)
        case functionConstants([String])

        var errorDescription: String? {
            switch self {
            case .missing(let name): "the source hides the engine's function \(name)"
            case .functionConstants(let names):
                "function constants aren't supported (\(names.joined(separator: ", "))); use a parameter of the manifest or a plain constant"
            }
        }
    }

    /// The function `name`, checked. A pipeline descriptor with a missing or unspecialized function aborts the app instead of throwing.
    static func entryPoint(_ name: String, _ type: MTLFunctionType, in library: any MTLLibrary) throws -> any MTLFunction {
        guard let function = library.makeFunction(name: name), function.functionType == type else { throw EntryPointError.missing(name) }
        let constants = function.functionConstantsDictionary
        guard constants.isEmpty else { throw EntryPointError.functionConstants(constants.keys.sorted()) }
        return function
    }

    /// The first format is written; a second one is the line layer, which effects leave alone.
    private static func pipeline(_ fragment: String, label: String, formats: [MTLPixelFormat], library: any MTLLibrary,
                                 device: any MTLDevice, backend: ChartShaderBackend) throws -> any MTLRenderPipelineState {
        let vertexFunction = try entryPoint("dechart_vertex", .vertex, in: library)
        let fragmentFunction = try entryPoint(fragment, .fragment, in: library)
        switch backend {
        case .texture:
            let d = MTLRenderPipelineDescriptor()
            d.label = label
            d.vertexFunction = vertexFunction
            d.fragmentFunction = fragmentFunction
            for (i, format) in formats.enumerated() { d.colorAttachments[i].pixelFormat = format }
            return try device.makeRenderPipelineState(descriptor: d)
        case .tile:
            #if targetEnvironment(simulator)
            throw RendererError.setup("Metal 4 isn't available in the simulator")
            #else
            func function(_ name: String) -> MTL4LibraryFunctionDescriptor {
                let f = MTL4LibraryFunctionDescriptor()
                f.library = library
                f.name = name
                return f
            }
            let d = MTL4RenderPipelineDescriptor()
            d.label = label
            d.vertexFunctionDescriptor = function(vertexFunction.name)
            d.fragmentFunctionDescriptor = function(fragmentFunction.name)
            for (i, format) in formats.enumerated() {
                d.colorAttachments[i].pixelFormat = format
                if i > 0 { d.colorAttachments[i].writeMask = [] }
            }
            return try device.makeCompiler(descriptor: MTL4CompilerDescriptor()).makeRenderPipelineState(descriptor: d)
            #endif
        }
    }

    private static func halvePipeline(library: any MTLLibrary, device: any MTLDevice, backend: ChartShaderBackend) throws -> any MTLComputePipelineState {
        let halve = try entryPoint("dechart_halve", .kernel, in: library)
        switch backend {
        case .texture:
            return try device.makeComputePipelineState(function: halve)
        case .tile:
            #if targetEnvironment(simulator)
            throw RendererError.setup("Metal 4 isn't available in the simulator")
            #else
            let function = MTL4LibraryFunctionDescriptor()
            function.library = library
            function.name = halve.name
            let d = MTL4ComputePipelineDescriptor()
            d.computeFunctionDescriptor = function
            return try device.makeCompiler(descriptor: MTL4CompilerDescriptor()).makeComputePipelineState(descriptor: d)
            #endif
        }
    }

    // MARK: Messages

    /// Turns the compiler's text into errors about the user's source. Messages about generated code are explained instead.
    static func diagnostics(from log: String, shader: ChartShader) -> [ChartShaderError.Diagnostic] {
        struct Entry { var file: String; var line: Int; var column: Int; var isError: Bool; var message: String }
        var entries: [Entry] = []
        for line in log.split(separator: "\n") {
            guard let m = line.wholeMatch(of: #/(.+?):(\d+):(\d+): (fatal error|error|warning|note): (.*)/#) else { continue }
            entries.append(Entry(file: String(m.1), line: Int(m.2) ?? 0, column: Int(m.3) ?? 0,
                                 isError: m.4.hasSuffix("error"), message: String(m.5)))
        }
        let signature = "float4 effect(float4 color, ChartInput in, Params p" + (shader.input == .frame ? ", ChartFrame frame)" : ")")
        var result: [ChartShaderError.Diagnostic] = []
        for (i, entry) in entries.enumerated() where entry.isError {
            // The compiler points at the user's code in a note when the error itself is in the generated part.
            let note = entries[(i + 1)...].prefix { !$0.isError }.first { $0.file == ChartShaderProgram.userFile }
            var d = ChartShaderError.Diagnostic(message: entry.message)
            if entry.file == ChartShaderProgram.userFile {
                d.line = entry.line
                d.column = entry.column
                if shader.input == .pixel, entry.message.contains("ChartFrame") {
                    d.message += " (create the shader with reads: .frame to use it)"
                }
            } else if entry.file == ChartShaderProgram.parameterFile, shader.manifest.parameters.indices.contains(entry.line - 1) {
                d.message = "the parameter key \"\(shader.manifest.parameters[entry.line - 1].key)\" can't be used as a name in Metal"
            } else if entry.message.contains("'effect'") {
                d.line = note?.line
                d.message = "the source must define: \(signature)"
            } else if entry.message.contains("'prefilter'") {
                d.line = note?.line
                d.message = "prefilter must be: float4 prefilter(float4 color, ChartInput in, Params p)"
            } else if entry.message.contains("expected '}'"), let note {
                d.line = note.line
                d.message = "this '{' is never closed"
            } else if let note {
                d.line = note.line
            }
            if !result.contains(d) { result.append(d) }
        }
        // An unclosed brace also produces follow-up errors at the end of the source, which only hide the cause.
        let located = result.filter { $0.line != nil }
        if !located.isEmpty { result = located }
        return result.isEmpty ? [.init(message: log)] : Array(result.prefix(20))
    }
}
