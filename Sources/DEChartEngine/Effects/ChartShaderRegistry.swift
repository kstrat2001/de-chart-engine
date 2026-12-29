import Foundation
import Metal

/// The shaders registered with one renderer: checks them, compiles them in the background and hands the ready ones
/// to the render thread.
@MainActor
final class ChartShaderRegistry {
    private struct Entry {
        var shader: ChartShader
        var state: ChartShaderStatus.State
        /// What the chart draws. While an edited shader compiles, this is still the previous version.
        var compiled: CompiledChartShader?
        var token: Int
    }

    private let core: ChartRenderCore
    private var entries: [Entry] = []
    private var version = 0
    private var nextToken = 0
    private var notificationScheduled = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    /// Tokens still wanted, readable from the compile queue.
    private let current = TokenSet()

    var onChange: (@MainActor ([ChartShaderStatus]) -> Void)?

    init(core: ChartRenderCore) {
        self.core = core
    }

    var shaders: [ChartShader] { entries.map(\.shader) }
    var status: [ChartShaderStatus] {
        entries.enumerated().map { ChartShaderStatus(id: $0.offset, effectID: $0.element.shader.id, state: $0.element.state) }
    }
    private var isCompiling: Bool { entries.contains { $0.state == .compiling } }

    func set(_ shaders: [ChartShader]) {
        guard shaders != self.shaders else { return }
        let previous = entries
        entries = []
        for shader in shaders { entries.append(makeEntry(shader, previous: previous)) }
        current.replace(with: Set(entries.filter { $0.state == .compiling }.map(\.token)))
        for entry in entries where entry.state == .compiling { compile(entry) }
        publish()
    }

    private func makeEntry(_ shader: ChartShader, previous: [Entry]) -> Entry {
        func failed(_ reason: ChartShaderError.Reason, _ message: String) -> Entry {
            let error = ChartShaderError(effectID: shader.id, effectName: shader.manifest.name, reason: reason, diagnostics: [.init(message: message)])
            return Entry(shader: shader, state: .failed(error), compiled: nil, token: 0)
        }
        if EffectLibrary.manifest(shader.id) != nil {
            return failed(.reservedID, "the id belongs to a built-in effect")
        }
        if entries.contains(where: { $0.shader.id == shader.id }) {
            return failed(.duplicateID, "another shader earlier in the list has the same id; only the first one is used")
        }
        if let problem = shader.manifest.problem ?? Self.keyProblem(shader.manifest) {
            return failed(.invalidManifest, problem)
        }
        guard let device = core.device, core.isReady else {
            return failed(.unavailable, core.setupError ?? "no Metal device")
        }
        if let same = previous.first(where: { $0.shader == shader }) {
            switch same.state {
            case .compiling, .ready: return same
            case .failed(let error) where error.reason == .compileFailed: return same
            case .failed: break // for example a duplicate whose twin is gone
            }
        }
        let old = previous.first { $0.shader.id == shader.id && $0.compiled != nil }
        if let compiled = ChartShaderCompiler.cached(shader, device: device) {
            return Entry(shader: shader, state: .ready, compiled: compiled, token: 0)
        }
        nextToken += 1
        return Entry(shader: shader, state: .compiling, compiled: old?.compiled, token: nextToken)
    }

    /// Parameter keys become member names in Metal. Reserved words are left for the compiler to report.
    private static func keyProblem(_ manifest: EffectManifest) -> String? {
        manifest.parameters.first { $0.key.wholeMatch(of: #/[A-Za-z_][A-Za-z0-9_]*/#) == nil }
            .map { "the parameter key \"\($0.key)\" can't be used as a name in Metal (use letters, digits and _)" }
    }

    private func compile(_ entry: Entry) {
        guard let device = core.device else { return }
        let token = entry.token
        let current = self.current
        ChartShaderCompiler.compile(entry.shader, device: device, isCurrent: { current.contains(token) }) { [weak self] result in
            Task { @MainActor in self?.finish(token: token, result) }
        }
    }

    private func finish(token: Int, _ result: Result<CompiledChartShader, ChartShaderError>) {
        guard let i = entries.firstIndex(where: { $0.token == token && $0.state == .compiling }) else { return }
        switch result {
        case .success(let compiled):
            entries[i].state = .ready
            entries[i].compiled = compiled
        case .failure(let error):
            entries[i].state = .failed(error)
            entries[i].compiled = nil
        }
        publish()
    }

    private func publish() {
        version += 1
        let ready = entries.compactMap(\.compiled)
        let version = version
        core.update { $0.shaders = ready; $0.shaderVersion = version }
        if !isCompiling {
            for continuation in waiting { continuation.resume() }
            waiting = []
        }
        // Later, because SwiftUI sets shaders during a view update, when state mustn't change.
        guard onChange != nil, !notificationScheduled else { return }
        notificationScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            notificationScheduled = false
            onChange?(status)
        }
    }

    func waitUntilCompiled() async {
        guard isCompiling else { return }
        await withCheckedContinuation { waiting.append($0) }
    }
}

private final class TokenSet: @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: Set<Int> = []
    func replace(with new: Set<Int>) { lock.withLock { tokens = new } }
    func contains(_ token: Int) -> Bool { lock.withLock { tokens.contains(token) } }
}

extension ChartRenderer {
    /// Custom effects, drawn over the finished chart in this order.
    ///
    /// Their values come from `effects`; one that `effects` doesn't mention uses its manifest's defaults, and values for
    /// effects that aren't registered are ignored. Shaders compile in the background: the chart keeps drawing, and an
    /// effect appears when it is ready. If two shaders share an id, the first is used and the other reports an error.
    public var shaders: [ChartShader] {
        get { shaderRegistry.shaders }
        set { shaderRegistry.set(newValue) }
    }

    /// One entry per registered shader, in the same order.
    public var shaderStatus: [ChartShaderStatus] { shaderRegistry.status }

    /// Called on the main actor after `shaderStatus` changed.
    public var onShaderStatusChange: (@MainActor ([ChartShaderStatus]) -> Void)? {
        get { shaderRegistry.onChange }
        set { shaderRegistry.onChange = newValue }
    }

    /// Waits until every registered shader is ready or has failed. Call it before `snapshot` to be sure the effects are in the image.
    @discardableResult
    public func prepareShaders() async -> [ChartShaderStatus] {
        await shaderRegistry.waitUntilCompiled()
        return shaderRegistry.status
    }
}
