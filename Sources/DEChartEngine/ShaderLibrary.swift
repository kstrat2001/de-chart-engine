import CryptoKit
import Foundation
import Metal
import os

/// How the engine loaded its Metal shader library on startup.
public enum ShaderLoadSource: String, Sendable, Equatable {
    /// Loaded from a precompiled `.metallib` file (no runtime MSL compilation).
    case precompiledMetallib
    /// Compiled from the bundled `Chart.metal` source at runtime.
    case runtimeSource
}

/// Measured startup diagnostics for shader library and render pipeline creation.
public struct ChartShaderDiagnostics: Sendable, Equatable {
    /// Whether shaders came from a precompiled `.metallib` or runtime source compilation.
    public var source: ShaderLoadSource
    /// Time in milliseconds to load or compile the `MTLLibrary`.
    public var libraryLoadMs: Double
    /// Time in milliseconds to build all render pipeline states.
    public var pipelineLoadMs: Double
    /// Whether an on-disk binary pipeline archive (`MTL4Archive` / `MTLBinaryArchive`) accelerated pipeline creation.
    public var binaryArchiveHit: Bool
    /// Path of the on-disk binary archive file used or written, if any.
    public var binaryArchivePath: String?
    /// Whether the `MTLLibrary` was served from the in-process device cache.
    public var inMemoryCacheHit: Bool

    /// Combined library + pipeline initialization time in milliseconds.
    public var totalInitMs: Double { libraryLoadMs + pipelineLoadMs }

    public init(
        source: ShaderLoadSource,
        libraryLoadMs: Double,
        pipelineLoadMs: Double,
        binaryArchiveHit: Bool,
        binaryArchivePath: String? = nil,
        inMemoryCacheHit: Bool = false
    ) {
        self.source = source
        self.libraryLoadMs = libraryLoadMs
        self.pipelineLoadMs = pipelineLoadMs
        self.binaryArchiveHit = binaryArchiveHit
        self.binaryArchivePath = binaryArchivePath
        self.inMemoryCacheHit = inMemoryCacheHit
    }
}

/// Loads the engine shaders, preferring a precompiled `.metallib` when available and falling back
/// to runtime MSL compilation (MSL 4.0 on device/macOS, MSL 3.2 on iOS Simulator).
///
/// Also manages an on-disk binary pipeline archive (`MTL4Archive` on Metal 4 devices, `MTLBinaryArchive`
/// on iOS Simulator) keyed by shader source fingerprint, GPU identity, OS version, and pixel formats so
/// render pipeline compilation is cached across app launches.
enum ShaderLibrary {
    struct LoadedLibrary {
        var library: any MTLLibrary
        var source: ShaderLoadSource
        var fingerprint: String
        var inMemoryCacheHit: Bool
    }

    /// Entry points required by `ChartRenderCore`. A precompiled metallib missing any of these
    /// (for example, a stale build) is skipped in favor of runtime source compilation.
    static let requiredFunctions: Set<String> = [
        "candle_vertex", "candle_fragment",
        "volume_vertex",
        "fill_vertex", "fill_fragment",
        "line_vertex", "line_fragment",
        "composite_vertex", "composite_fragment",
        "grid_vertex", "grid_fragment",
        "depth_fill_vertex", "depth_line_vertex", "depth_line_fragment",
        "depth_glow_vertex", "depth_glow_fragment", "depth_light_fragment",
        "heatmap_vertex", "heatmap_fragment",
    ]

    /// Platform-specific precompiled metallib stem searched first in the bundle.
    static var platformMetallibName: String {
        #if targetEnvironment(simulator)
        "DEChartEngine-iossimulator"
        #elseif os(iOS)
        "DEChartEngine-ios"
        #else
        "DEChartEngine-macos"
        #endif
    }

    /// Chart.metal is compiled in parts, so a chart that starts doesn't wait for shaders it may never use.
    /// A precompiled library holds all of them.
    enum Part: String {
        case chart, heatmap

        /// Leaves the other part out.
        var macro: String { self == .chart ? "DECHART_WITHOUT_HEATMAP" : "DECHART_ONLY_HEATMAP" }
    }

    private struct CacheKey: Hashable {
        var device: UInt64
        var part: Part
    }

    private struct CachedLibrary: @unchecked Sendable {
        var library: any MTLLibrary
        var source: ShaderLoadSource
        var fingerprint: String
    }

    private struct CachedSource: Sendable {
        var source: String
        var fingerprint: String
    }

    private static let libraryCache = OSAllocatedUnfairLock(initialState: [CacheKey: CachedLibrary]())
    private static let sourceCache = OSAllocatedUnfairLock(initialState: CachedSource?.none)
    private static let archiveFileLock = OSAllocatedUnfairLock()

    /// Clears the in-process shader library cache (useful for cold-start benchmarks and tests).
    static func clearInMemoryCache() {
        libraryCache.withLock { $0.removeAll() }
    }

    /// Loads the shader library for `device`.
    static func make(
        device: any MTLDevice,
        part: Part = .chart,
        metallibURL: URL? = nil,
        bundle: Bundle = .module,
        useInMemoryCache: Bool = true
    ) throws -> LoadedLibrary {
        let cacheKey = CacheKey(device: device.registryID, part: part)
        if useInMemoryCache && metallibURL == nil && bundle == .module {
            if let cached = libraryCache.withLock({ $0[cacheKey] }) {
                return LoadedLibrary(
                    library: cached.library,
                    source: cached.source,
                    fingerprint: cached.fingerprint,
                    inMemoryCacheHit: true
                )
            }
        }

        // Compute the Chart.metal fingerprint once (used to key binary pipeline archives).
        let sourceBundle = try? loadChartSource(bundle: bundle)
        let sourceFingerprint = sourceBundle?.fingerprint ?? "no-source"

        // 1. Prefer a precompiled .metallib when available and valid.
        for candidate in candidateMetallibURLs(explicit: metallibURL, bundle: bundle) {
            if let lib = tryLoadPrecompiled(url: candidate, device: device) {
                let fp = fingerprintForFile(url: candidate) ?? sourceFingerprint
                if useInMemoryCache && metallibURL == nil && bundle == .module {
                    libraryCache.withLock { $0[cacheKey] = CachedLibrary(library: lib, source: .precompiledMetallib, fingerprint: fp) }
                }
                return LoadedLibrary(library: lib, source: .precompiledMetallib, fingerprint: fp, inMemoryCacheHit: false)
            }
        }

        // 2. Fallback: compile Chart.metal from source at runtime.
        let chartSource: CachedSource
        if let sourceBundle {
            chartSource = sourceBundle
        } else {
            chartSource = try loadChartSource(bundle: bundle)
        }

        let options = MTLCompileOptions()
        var macros = [part.macro: NSNumber(value: 1)]
        #if targetEnvironment(simulator)
        // The simulator Metal compiler may lag; allow MSL 3.2 there only.
        options.languageVersion = .version3_2
        // DECHART_SIMULATOR switches the line layer to a stored texture + texture-sampling composite,
        // because the simulator cannot read render targets from fragment shaders.
        for name in ["DECHART_ALLOW_MSL3", "DECHART_SIMULATOR"] { macros[name] = NSNumber(value: 1) }
        #else
        options.languageVersion = .version4_0
        #endif
        options.preprocessorMacros = macros
        options.mathMode = .fast
        let library = try device.makeLibrary(source: chartSource.source, options: options)
        if useInMemoryCache && metallibURL == nil && bundle == .module {
            libraryCache.withLock {
                $0[cacheKey] = CachedLibrary(library: library, source: .runtimeSource, fingerprint: chartSource.fingerprint)
            }
        }
        return LoadedLibrary(library: library, source: .runtimeSource, fingerprint: chartSource.fingerprint, inMemoryCacheHit: false)
    }

    static func candidateMetallibURLs(explicit: URL?, bundle: Bundle) -> [URL] {
        var urls: [URL] = []
        if let explicit { urls.append(explicit) }
        let names = [platformMetallibName, "DEChartEngine", "default"]
        for name in names {
            if let u = bundle.url(forResource: name, withExtension: "metallib", subdirectory: "Shaders") { urls.append(u) }
            if let u = bundle.url(forResource: name, withExtension: "metallib") { urls.append(u) }
        }
        if bundle != .main {
            for name in [platformMetallibName, "DEChartEngine"] {
                if let u = Bundle.main.url(forResource: name, withExtension: "metallib") { urls.append(u) }
            }
        }
        return urls
    }

    private static func tryLoadPrecompiled(url: URL, device: any MTLDevice) -> (any MTLLibrary)? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let library = try? device.makeLibrary(URL: url) else { return nil }
        let names = Set(library.functionNames)
        guard requiredFunctions.isSubset(of: names) else { return nil }
        return library
    }

    private static func loadChartSource(bundle: Bundle) throws -> CachedSource {
        if bundle == .module, let cached = sourceCache.withLock({ $0 }) {
            return cached
        }
        guard let url = bundle.url(forResource: "Chart", withExtension: "metal", subdirectory: "Shaders") else {
            throw RendererError.setup("Chart.metal missing from bundle")
        }
        let source = try String(contentsOf: url, encoding: .utf8)
        let digest = SHA256.hash(data: Data(source.utf8))
        let fingerprint = digest.map { String(format: "%02x", $0) }.joined()
        let entry = CachedSource(source: source, fingerprint: fingerprint)
        if bundle == .module {
            sourceCache.withLock { $0 = entry }
        }
        return entry
    }

    private static func fingerprintForFile(url: URL) -> String? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: On-disk binary pipeline archive

    static var defaultPipelineCacheDirectory: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("com.darklyenergized.DEChartEngine/PipelineArchives", isDirectory: true)
    }

    /// Computes a deterministic cache file URL keyed by shader fingerprint, GPU name, OS version, and pixel formats.
    static func pipelineArchiveURL(
        directory: URL,
        fingerprint: String,
        device: any MTLDevice,
        pixelFormat: MTLPixelFormat,
        layerFormat: MTLPixelFormat
    ) -> URL {
        #if targetEnvironment(simulator)
        let schema = "v2-sim-binarchive"
        let ext = "metallibarchive"
        #else
        let schema = "v1-mtl4-archive"
        let ext = "mtl4archive"
        #endif
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        let rawKey = "\(schema)|\(fingerprint)|\(device.name)|\(osVersion)|\(pixelFormat.rawValue)|\(layerFormat.rawValue)"
        let hash = SHA256.hash(data: Data(rawKey.utf8))
        let shortKey = hash.prefix(16).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("pipelines-\(shortKey).\(ext)")
    }

    /// Sidecar file storing the SHA-256 checksum of a persisted pipeline archive so corrupt or truncated
    /// files are rejected before being handed to Metal's archive loader.
    static func archiveChecksumURL(for archiveURL: URL) -> URL {
        archiveURL.appendingPathExtension("sha256")
    }

    /// Returns true only when `archiveURL` exists, is non-empty, and matches its SHA-256 sidecar.
    static func verifyArchiveIntegrity(at archiveURL: URL) -> Bool {
        archiveFileLock.withLock {
            let checksumURL = archiveChecksumURL(for: archiveURL)
            guard let expected = try? String(contentsOf: checksumURL, encoding: .utf8)
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  expected.count == 64,
                  let actual = fingerprintForFile(url: archiveURL) else {
                return false
            }
            return actual == expected
        }
    }

    /// Removes an archive and its checksum sidecar.
    static func removeArchive(at archiveURL: URL) {
        archiveFileLock.withLock {
            try? FileManager.default.removeItem(at: archiveURL)
            try? FileManager.default.removeItem(at: archiveChecksumURL(for: archiveURL))
        }
    }

    /// Atomically commits `tempURL` to `destination` and writes its SHA-256 sidecar.
    static func commitAtomicArchive(from tempURL: URL, to destination: URL) {
        archiveFileLock.withLock {
            let fm = FileManager.default
            do {
                guard let digest = fingerprintForFile(url: tempURL) else {
                    try? fm.removeItem(at: tempURL)
                    return
                }
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: destination.path) {
                    _ = try fm.replaceItemAt(destination, withItemAt: tempURL)
                } else {
                    try fm.moveItem(at: tempURL, to: destination)
                }
                let checksumURL = archiveChecksumURL(for: destination)
                try Data(digest.utf8).write(to: checksumURL, options: .atomic)
            } catch {
                try? fm.removeItem(at: tempURL)
                try? fm.removeItem(at: destination)
                try? fm.removeItem(at: archiveChecksumURL(for: destination))
            }
        }
    }
}
