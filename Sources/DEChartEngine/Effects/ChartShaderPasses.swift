import Metal
import simd

/// The newest price, for effects that react to it. Fractions of the chart, from the bottom left.
struct ChartShaderPrice: Equatable {
    var x: Double
    var y: Double
    var direction: Float
    var change: Float

    /// nil when there is nothing finite to report. `index` is the sample's position; `lo` and `hi` are the visible samples.
    init?(open: Double, close: Double, index: Int, lo: Double, hi: Double, range: (min: Double, max: Double)) {
        let span = range.max - range.min
        x = (Double(index) + 0.5 - lo) / (hi - lo)
        y = (close - range.min) / span
        let change = (close - open) / span
        guard span > 0, hi > lo, x.isFinite, y.isFinite, change.isFinite else { return nil }
        direction = close >= open ? 1 : -1
        self.change = Float(min(max(change, -1), 1))
    }
}

/// What an effect knows about the frame.
struct ChartShaderInput: Equatable {
    var size: SIMD2<Float>
    var scale: Float
    var time: Float
    var background: SIMD4<Float>
    var price: ChartShaderPrice?

    /// Must match dechart_input in ChartShaderProgram.
    var packed: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) {
        // Far outside when there is no price or it is panned away, but always finite.
        func pixel(_ fraction: Double, _ size: Float) -> Float { Float(min(max(fraction, -100), 100)) * size }
        let position = price.map { SIMD2(pixel($0.x, size.x), pixel(1 - $0.y, size.y)) } ?? size * -100
        return (SIMD4(size.x, size.y, scale, time),
                SIMD4(position.x, position.y, price?.direction ?? 0, price?.change ?? 0),
                background)
    }
}

/// Draws custom effects after the chart. Used by one ChartRenderCore, with its render lock held.
///
/// Pixel effects draw at the end of the render pass that holds the color they change, reading it from tile memory.
/// An effect that reads the frame starts a new pass, so the chart goes to a texture first and only the last pass writes
/// the drawable. The simulator can't read render targets, so there every effect gets a pass of its own.
final class ChartShaderPasses {
    struct Step {
        var compiled: CompiledChartShader
        var parametersOffset: Int
    }

    /// One frame's effects. `passes[0]` belongs to the chart's own pass and may be empty.
    struct Plan {
        var passes: [[Step]]
        var buffer: any MTLBuffer
        /// Where each pass but the last one draws.
        var targets: [any MTLTexture]
        var soft: Soft?
        /// Where the chart itself draws.
        var chartTarget: any MTLTexture { targets.first ?? output }
        var output: any MTLTexture
    }

    /// The half-size blurred copy, and a view of each of its levels.
    struct Soft {
        var texture: any MTLTexture
        var levels: [any MTLTexture]
    }

    static let softFormat = MTLPixelFormat.rgba16Float
    private static let noLight = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
    private static let halveGroup = MTLSize(width: 8, height: 8, depth: 1)
    /// Constant buffer offsets are aligned for every GPU family, the simulator's included.
    private static let offsetAlignment = 256

    private let device: any MTLDevice
    private let backend: ChartShaderBackend
    /// Textures that hold the finished chart between passes: two take turns, whatever the number of effects.
    private var frames: [any MTLTexture] = []
    private var soft: Soft?
    private var buffers: [(any MTLBuffer)?]
    /// Metal 4 command buffers don't retain what they use, so each slot keeps its pipelines until it is reused.
    private var slotShaders: [[CompiledChartShader]]
    /// Replaced resources, kept until the GPU has finished `frame`.
    private var retired: [(frame: UInt64, allocation: any MTLAllocation)] = []

    private var valuesKey: (version: Int, effects: ChartEffects)?
    private var active: [(shader: CompiledChartShader, values: [SIMD4<Float>])] = []

    private var residencySet: (any MTLResidencySet)?
    #if !targetEnvironment(simulator)
    private var argumentTable: (any MTL4ArgumentTable)?
    #endif

    /// `queue` receives a residency set for the effects' textures and buffers. Not needed for the classic backend.
    init?(device: any MTLDevice, backend: ChartShaderBackend = .current, slots: Int, addResidencySet: (any MTLResidencySet) -> Void = { _ in }) {
        self.device = device
        self.backend = backend
        buffers = Array(repeating: nil, count: slots)
        slotShaders = Array(repeating: [], count: slots)
        #if !targetEnvironment(simulator)
        if backend == .tile {
            let table = MTL4ArgumentTableDescriptor()
            table.maxBufferBindCount = 2
            table.maxTextureBindCount = 2
            guard let argumentTable = try? device.makeArgumentTable(descriptor: table),
                  let residencySet = try? device.makeResidencySet(descriptor: MTLResidencySetDescriptor()) else { return nil }
            self.argumentTable = argumentTable
            self.residencySet = residencySet
            addResidencySet(residencySet)
        }
        #endif
    }

    var isHoldingTextures: Bool { !frames.isEmpty || soft != nil }

    /// Picks the effects to draw this frame and writes their inputs. Returns nil when none is on, which costs nothing further.
    /// `frame` is the number the GPU signals when it finishes this frame, `completed` the last one it signaled.
    func plan(shaders: [CompiledChartShader], version: Int, effects: ChartEffects, input: ChartShaderInput,
              output: any MTLTexture, slot: Int, frame: UInt64, completed: UInt64) -> Plan? {
        release(completed: completed)
        updateValues(shaders: shaders, version: version, effects: effects)
        slotShaders[slot] = active.map(\.shader)
        guard !active.isEmpty, let buffer = writeInputs(input, slot: slot) else {
            retireTextures(frame: frame)
            return nil
        }

        var passes: [[Step]] = [[]]
        var offset = Self.align(MemoryLayout<SIMD4<Float>>.stride * 3)
        for (shader, values) in active {
            if shader.shader.input == .frame || backend == .texture { passes.append([]) }
            passes[passes.count - 1].append(Step(compiled: shader, parametersOffset: offset))
            offset += Self.align(max(values.count, 1) * MemoryLayout<SIMD4<Float>>.stride)
        }
        let needsSoft = active.contains { $0.shader.program.usesBlur }
        guard let textures = textures(count: min(passes.count - 1, 2), soft: needsSoft, like: output, frame: frame) else { return nil }
        let targets = (0..<(passes.count - 1)).map { textures[$0 % 2] }
        return Plan(passes: passes, buffer: buffer, targets: targets, soft: soft, output: output)
    }

    /// Whether an effect draws: registered, switched on, and with a strength above zero.
    static func isVisible(_ manifest: EffectManifest, in effects: ChartEffects) -> Bool {
        let state = effects[manifest.id]
        if manifest.toggleable, !(state?.enabled ?? manifest.enabledByDefault) { return false }
        guard let key = manifest.strengthKey, let parameter = manifest.parameter(key),
              let strength = parameter.sanitized(state?.values[key]).floatValue else { return true }
        return strength != 0
    }

    // MARK: Inputs

    private func updateValues(shaders: [CompiledChartShader], version: Int, effects: ChartEffects) {
        if let valuesKey, valuesKey.version == version, valuesKey.effects == effects { return }
        valuesKey = (version, effects)
        active = shaders.compactMap { compiled in
            let manifest = compiled.shader.manifest
            guard Self.isVisible(manifest, in: effects) else { return nil }
            return (compiled, ChartShaderProgram.pack(manifest, effects[manifest.id]?.values))
        }
    }

    private static func align(_ length: Int) -> Int { (length + offsetAlignment - 1) / offsetAlignment * offsetAlignment }

    private func writeInputs(_ input: ChartShaderInput, slot: Int) -> (any MTLBuffer)? {
        let header = Self.align(MemoryLayout<SIMD4<Float>>.stride * 3)
        let length = active.reduce(header) { $0 + Self.align(max($1.values.count, 1) * MemoryLayout<SIMD4<Float>>.stride) }
        if (buffers[slot]?.length ?? 0) < length {
            // The slot's previous frame has finished, so its old buffer is free.
            if let old = buffers[slot] { residencySet?.removeAllocation(old) }
            buffers[slot] = device.makeBuffer(length: max(length, 4096), options: .storageModeShared)
            buffers[slot]?.label = "chart effects \(slot)"
            if let new = buffers[slot] { residencySet?.addAllocation(new) }
            residencySet?.commit()
        }
        guard let buffer = buffers[slot] else { return nil }
        let packed = input.packed
        buffer.contents().storeBytes(of: packed.0, as: SIMD4<Float>.self)
        buffer.contents().storeBytes(of: packed.1, toByteOffset: 16, as: SIMD4<Float>.self)
        buffer.contents().storeBytes(of: packed.2, toByteOffset: 32, as: SIMD4<Float>.self)
        var offset = header
        for (_, values) in active {
            values.withUnsafeBytes { raw in
                if let base = raw.baseAddress { (buffer.contents() + offset).copyMemory(from: base, byteCount: raw.count) }
            }
            offset += Self.align(max(values.count, 1) * MemoryLayout<SIMD4<Float>>.stride)
        }
        return buffer
    }

    // MARK: Textures

    private func textures(count: Int, soft needsSoft: Bool, like output: any MTLTexture, frame: UInt64) -> [any MTLTexture]? {
        let width = output.width, height = output.height
        if let first = frames.first, first.width != width || first.height != height { retireTextures(frame: frame) }
        while frames.count > count { retire(frames.removeLast(), frame: frame) }
        if !needsSoft, let old = soft { retire(old.texture, frame: frame); soft = nil }
        var added = false
        while frames.count < count {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: ChartRenderCore.pixelFormat, width: width, height: height, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]
            d.storageMode = .private
            guard let texture = device.makeTexture(descriptor: d) else { return nil }
            texture.label = "chart frame copy \(frames.count)"
            residencySet?.addAllocation(texture)
            frames.append(texture)
            added = true
        }
        if needsSoft, soft == nil {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Self.softFormat, width: max(width / 2, 1), height: max(height / 2, 1), mipmapped: true)
            d.usage = [.renderTarget, .shaderRead, .shaderWrite]
            d.storageMode = .private
            guard let texture = device.makeTexture(descriptor: d) else { return nil }
            texture.label = "chart soft copy"
            let levels = (0..<texture.mipmapLevelCount).compactMap {
                texture.makeTextureView(pixelFormat: Self.softFormat, textureType: .type2D, levels: $0..<($0 + 1), slices: 0..<1)
            }
            guard levels.count == texture.mipmapLevelCount else { return nil }
            residencySet?.addAllocation(texture)
            soft = Soft(texture: texture, levels: levels)
            added = true
        }
        if added { residencySet?.commit() }
        return frames
    }

    private func retireTextures(frame: UInt64) {
        for texture in frames { retire(texture, frame: frame) }
        frames = []
        if let soft { retire(soft.texture, frame: frame) }
        soft = nil
    }

    /// Frames before `frame` may still use it.
    private func retire(_ allocation: any MTLAllocation, frame: UInt64) {
        retired.append((frame - 1, allocation))
    }

    private func release(completed: UInt64) {
        guard retired.contains(where: { $0.frame <= completed }) else { return }
        for item in retired where item.frame <= completed { residencySet?.removeAllocation(item.allocation) }
        retired.removeAll { $0.frame <= completed }
        residencySet?.commit()
    }

    var retiredCount: Int { retired.count }

    #if !targetEnvironment(simulator)
    // MARK: Metal 4

    /// Draws the effects that belong to the chart's own pass. Call last, before ending the encoder.
    func finishChartPass(_ plan: Plan, encoder: any MTL4RenderCommandEncoder) {
        draw(plan.passes[0], plan: plan, source: nil, encoder: encoder)
        guard plan.passes.count > 1 else { return }
        encoder.barrier(afterStages: .fragment, beforeQueueStages: .fragment, visibilityOptions: .device)
    }

    /// Encodes the passes after the chart's. `lineLayer` is the memoryless attachment every effect pipeline expects.
    func encodeRemainingPasses(_ plan: Plan, commandBuffer: any MTL4CommandBuffer, lineLayer: any MTLTexture) {
        guard let argumentTable else { return }
        for i in plan.passes.indices.dropFirst() {
            let source = plan.targets[i - 1]
            let target = i < plan.targets.count ? plan.targets[i] : plan.output

            if let first = plan.passes[i].first, let blur = first.compiled.blur, let soft = plan.soft {
                let pass = MTL4RenderPassDescriptor()
                pass.colorAttachments[0].texture = soft.levels[0]
                // Pixels a prefilter discards add no light.
                pass.colorAttachments[0].loadAction = first.compiled.program.discards ? .clear : .dontCare
                pass.colorAttachments[0].clearColor = Self.noLight
                pass.colorAttachments[0].storeAction = .store
                if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) {
                    encoder.setViewport(Self.viewport(soft.levels[0]))
                    argumentTable.setAddress(plan.buffer.gpuAddress, index: 0)
                    argumentTable.setAddress(plan.buffer.gpuAddress + UInt64(first.parametersOffset), index: 1)
                    argumentTable.setTexture(source.gpuResourceID, index: 0)
                    argumentTable.setTexture(source.gpuResourceID, index: 1)
                    encoder.setArgumentTable(argumentTable, stages: .fragment)
                    encoder.setRenderPipelineState(blur.prefilter)
                    encoder.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 3)
                    encoder.barrier(afterStages: .fragment, beforeQueueStages: [.fragment, .dispatch], visibilityOptions: .device)
                    encoder.endEncoding()
                }
                if soft.levels.count > 1, let encoder = commandBuffer.makeComputeCommandEncoder() {
                    encoder.setComputePipelineState(blur.halve)
                    encoder.setArgumentTable(argumentTable)
                    for level in soft.levels.indices.dropFirst() {
                        argumentTable.setTexture(soft.levels[level - 1].gpuResourceID, index: 0)
                        argumentTable.setTexture(soft.levels[level].gpuResourceID, index: 1)
                        encoder.dispatchThreadgroups(threadgroupsPerGrid: Self.groups(for: soft.levels[level]), threadsPerThreadgroup: Self.halveGroup)
                        encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    }
                    encoder.barrier(afterStages: .dispatch, beforeQueueStages: .fragment, visibilityOptions: .device)
                    encoder.endEncoding()
                }
            }

            let pass = MTL4RenderPassDescriptor()
            pass.colorAttachments[0].texture = target
            pass.colorAttachments[0].loadAction = .dontCare
            pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[1].texture = lineLayer
            pass.colorAttachments[1].loadAction = .dontCare
            pass.colorAttachments[1].storeAction = .dontCare
            if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) {
                encoder.setViewport(Self.viewport(target))
                draw(plan.passes[i], plan: plan, source: source, encoder: encoder)
                // Also keeps the next frame from drawing into a texture this pass still reads.
                encoder.barrier(afterStages: .fragment, beforeQueueStages: [.fragment, .dispatch], visibilityOptions: .device)
                encoder.endEncoding()
            }
        }
    }

    private func draw(_ steps: [Step], plan: Plan, source: (any MTLTexture)?, encoder: any MTL4RenderCommandEncoder) {
        guard let argumentTable else { return }
        for step in steps {
            argumentTable.setAddress(plan.buffer.gpuAddress, index: 0)
            argumentTable.setAddress(plan.buffer.gpuAddress + UInt64(step.parametersOffset), index: 1)
            if let source {
                argumentTable.setTexture(source.gpuResourceID, index: 0)
                argumentTable.setTexture((plan.soft?.texture ?? source).gpuResourceID, index: 1)
            }
            encoder.setArgumentTable(argumentTable, stages: .fragment)
            // The pass starts empty, so what the effect discards must be there first.
            if let copy = step.compiled.copy {
                encoder.setRenderPipelineState(copy)
                encoder.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 3)
            }
            encoder.setRenderPipelineState(step.compiled.effect)
            encoder.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 3)
        }
    }

    private static func viewport(_ texture: any MTLTexture) -> MTLViewport {
        MTLViewport(originX: 0, originY: 0, width: Double(texture.width), height: Double(texture.height), znear: 0, zfar: 1)
    }
    #endif

    private static func groups(for texture: any MTLTexture) -> MTLSize {
        MTLSize(width: (texture.width + halveGroup.width - 1) / halveGroup.width, height: (texture.height + halveGroup.height - 1) / halveGroup.height, depth: 1)
    }

    // MARK: Classic Metal

    #if targetEnvironment(simulator) || DEBUG
    /// The simulator's version of encodeRemainingPasses. Compiled into debug builds on every platform so tests can run it.
    func encodeRemainingPasses(_ plan: Plan, commandBuffer: any MTLCommandBuffer) {
        for i in plan.passes.indices.dropFirst() {
            guard let step = plan.passes[i].first else { continue }
            let source = plan.targets[i - 1]
            let target = i < plan.targets.count ? plan.targets[i] : plan.output

            func encode(to target: any MTLTexture, soft: any MTLTexture, pipelines: [any MTLRenderPipelineState], load: MTLLoadAction = .dontCare) {
                let pass = MTLRenderPassDescriptor()
                pass.colorAttachments[0].texture = target
                pass.colorAttachments[0].loadAction = load
                pass.colorAttachments[0].clearColor = Self.noLight
                pass.colorAttachments[0].storeAction = .store
                guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
                encoder.setFragmentBuffer(plan.buffer, offset: 0, index: 0)
                encoder.setFragmentBuffer(plan.buffer, offset: step.parametersOffset, index: 1)
                encoder.setFragmentTexture(source, index: 0)
                encoder.setFragmentTexture(soft, index: 1)
                for pipeline in pipelines {
                    encoder.setRenderPipelineState(pipeline)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                }
                encoder.endEncoding()
            }

            if let blur = step.compiled.blur, let soft = plan.soft {
                encode(to: soft.levels[0], soft: source, pipelines: [blur.prefilter], load: step.compiled.program.discards ? .clear : .dontCare)
                if soft.levels.count > 1, let encoder = commandBuffer.makeComputeCommandEncoder() {
                    encoder.setComputePipelineState(blur.halve)
                    for level in soft.levels.indices.dropFirst() {
                        encoder.setTexture(soft.levels[level - 1], index: 0)
                        encoder.setTexture(soft.levels[level], index: 1)
                        encoder.dispatchThreadgroups(Self.groups(for: soft.levels[level]), threadsPerThreadgroup: Self.halveGroup)
                    }
                    encoder.endEncoding()
                }
            }
            encode(to: target, soft: plan.soft?.texture ?? source, pipelines: [step.compiled.copy, step.compiled.effect].compactMap(\.self))
        }
    }
    #endif
}
