import DEChartEngine
import SwiftUI
import UniformTypeIdentifiers

/// Side panel with controls generated from the engine's effect manifests, plus preset and series pickers.
/// Scrolls so every effect is reachable; `LookModel.focusSection` scrolls to a section.
struct EffectsPanel: View {
    @Bindable var look: LookModel
    @State private var exporting = false
    @State private var importing = false
    @State private var error: String?

    static let topID = "top"

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    header.id(Self.topID)
                    ForEach(look.effects.manifests) { manifest in
                        section(manifest).id(manifest.id)
                    }
                }
                .padding(14)
            }
            .onChange(of: look.focusSection) { _, id in
                guard let id else { return }
                withAnimation(.smooth(duration: 0.7)) { proxy.scrollTo(id, anchor: .top) }
            }
            .task {
                // Honors --panel-section once the panel has been laid out.
                try? await Task.sleep(for: .milliseconds(400))
                if let id = look.focusSection { proxy.scrollTo(id, anchor: .top) }
            }
        }
        .background(Color(red: 0.085, green: 0.095, blue: 0.115))
        .fileExporter(isPresented: $exporting,
                      document: PresetDocument(preset: look.currentPreset(named: look.presetName ?? "Custom")),
                      contentType: .json,
                      defaultFilename: "\(look.presetName ?? "Custom").dechart.json") { result in
            if case .failure(let e) = result { error = e.localizedDescription }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            // Read off the main actor; the file can be large or on a slow volume.
            Task {
                do {
                    let url = try result.get()
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    let data = try await Task.detached { try Data(contentsOf: url) }.value
                    look.load(try ChartPreset(jsonData: data, manifests: DemoShaders.manifests))
                    error = nil
                } catch {
                    self.error = "Couldn't load preset: \(error.localizedDescription)"
                }
            }
        }
    }

    // MARK: Header: preset and series

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Menu(look.presetName ?? "Custom") {
                    ForEach(look.allPresets) { preset in
                        Button(preset.name) { look.apply(preset) }
                    }
                }
                .help("Apply a preset")
                Spacer()
                Button { importing = true } label: { Image(systemName: "square.and.arrow.down") }
                    .help("Load a preset (.json)")
                Button { exporting = true } label: { Image(systemName: "square.and.arrow.up") }
                    .help("Save the current look as a preset (.json)")
                Button { look.apply(.classic) } label: { Image(systemName: "arrow.counterclockwise") }
                    .help("Reset to defaults")
            }
            .buttonStyle(.borderless)

            Picker("Series", selection: Binding(get: { look.series }, set: { look.series = $0; look.edited() })) {
                Text("Candles").tag(ChartSeries.candles)
                Text("Line").tag(ChartSeries.line)
                Text("Both").tag(ChartSeries.candlesAndLine)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .help("Candles, line, or a line over candles")

            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
    }

    // MARK: Effect sections

    private func section(_ manifest: EffectManifest) -> some View {
        let enabled = look.effects.isEnabled(manifest.id)
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(manifest.name).font(.subheadline.weight(.semibold))
                Spacer()
                if manifest.toggleable {
                    Toggle("", isOn: enabledBinding(manifest.id))
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .labelsHidden()
                }
            }
            .help(manifest.summary)
            if let error = look.shaderErrors[manifest.id] {
                Text(error).font(.caption.monospaced()).foregroundStyle(.red).textSelection(.enabled)
            }
            ForEach(manifest.parameters) { parameter in
                // Equatable rows: when one value changes (a slider drag, the showcase), only that row re-renders.
                ParameterRow(parameter: parameter,
                             value: look.effects.value(manifest.id, parameter.key) ?? parameter.defaultValue,
                             set: setter(manifest.id, parameter))
                    .equatable()
            }
            .disabled(!enabled)
            .opacity(enabled ? 1 : 0.45)
        }
        .padding(10)
        .background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
    }

    private func setter(_ id: String, _ parameter: EffectParameter) -> (EffectValue) -> Void {
        { [look] in look.effects.set($0, id, parameter.key); look.edited() }
    }

    private func enabledBinding(_ id: String) -> Binding<Bool> {
        Binding(
            get: { look.effects.isEnabled(id) },
            set: { look.effects.setEnabled($0, id); look.edited() })
    }
}

/// One compact control per parameter kind.
private struct ParameterRow: View, Equatable {
    let parameter: EffectParameter
    let value: EffectValue
    let set: (EffectValue) -> Void

    nonisolated static func == (a: Self, b: Self) -> Bool { a.parameter == b.parameter && a.value == b.value }

    var body: some View {
        HStack(spacing: 8) {
            Text(parameter.name)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: 96, alignment: .leading)
            switch parameter.kind {
            case .float:
                Slider(value: floatBinding, in: (parameter.min ?? 0)...(parameter.max ?? 1))
                    .controlSize(.small)
                Text(floatBinding.wrappedValue, format: .number.precision(.fractionLength(span >= 10 ? 1 : 2)))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 36, alignment: .trailing)
            case .toggle:
                Spacer(minLength: 0)
                Toggle("", isOn: boolBinding)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
            case .color:
                Spacer(minLength: 0)
                ColorPicker("", selection: colorBinding, supportsOpacity: false)
                    .labelsHidden()
            }
        }
        .frame(minHeight: 22)
        .help(parameter.help)
    }

    private var span: Float { (parameter.max ?? 1) - (parameter.min ?? 0) }

    private var floatBinding: Binding<Float> {
        Binding(get: { value.floatValue ?? 0 }, set: { set(.float($0)) })
    }

    private var boolBinding: Binding<Bool> {
        Binding(get: { value.boolValue ?? false }, set: { set(.toggle($0)) })
    }

    private var colorBinding: Binding<Color> {
        Binding(
            get: {
                let c = value.colorValue ?? [1, 1, 1, 1]
                return Color(.sRGB, red: Double(c.x), green: Double(c.y), blue: Double(c.z), opacity: 1)
            },
            set: {
                let r = $0.resolve(in: EnvironmentValues())
                let alpha = value.colorValue?.w ?? 1
                set(.color([r.red, r.green, r.blue, alpha]))
            })
    }
}

/// A preset as a JSON file for the system save and open panels.
struct PresetDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.json]
    var preset: ChartPreset

    init(preset: ChartPreset) { self.preset = preset }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        preset = try ChartPreset(jsonData: data)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: try preset.jsonData())
    }
}
