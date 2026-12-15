import Foundation
import Metal

/// Loads the engine's shaders.
///
/// Shaders are compiled from the bundled .metal source at runtime with MSL 4.0. This keeps the
/// build independent of Xcode's optional Metal Toolchain component and is the path custom effect
/// shaders will take. TODO: prefer a precompiled metallib when available.
enum ShaderLibrary {
    static func make(device: any MTLDevice) throws -> any MTLLibrary {
        guard let url = Bundle.module.url(forResource: "Chart", withExtension: "metal", subdirectory: "Shaders") else {
            throw RendererError.setup("Chart.metal missing from bundle")
        }
        let source = try String(contentsOf: url, encoding: .utf8)
        let options = MTLCompileOptions()
        #if targetEnvironment(simulator)
        // The simulator's Metal compiler may lag; allow MSL 3.2 there only.
        options.languageVersion = .version3_2
        options.preprocessorMacros = ["DECHART_ALLOW_MSL3": NSNumber(value: 1)]
        #else
        options.languageVersion = .version4_0
        #endif
        options.mathMode = .fast
        return try device.makeLibrary(source: source, options: options)
    }
}
