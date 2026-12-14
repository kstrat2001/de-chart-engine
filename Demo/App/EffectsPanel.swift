import DEChartEngine
import SwiftUI
import UniformTypeIdentifiers

/// Controls generated from the engine's effect manifests, plus preset load/save.
struct EffectsPanel: View {
    @Bindable var look: LookModel
    @State private var exporting = false
    @State private var importing = false
    @State private var error: String?

    var body: some View {
        Form {
            Section {
                HStack {
                    Menu(look.presetName ?? "Custom") {
                        ForEach(look.allPresets) { preset in
                            Button(preset.name) { look.apply(preset) }
                        }
                    }
                    .help("Apply a preset")
                    Spacer()
                    Button { importing = true } label: { Image(systemName: "square.and.arrow.down") }
                        .buttonStyle(.borderless)
                        .help("Load a preset (.json)")
                    Button { exporting = true } label: { Image(systemName: "square.and.arrow.up") }
                        .buttonStyle(.borderless)
                        .help("Save the current look as a preset (.json)")
                    Button { look.apply(.classic) } label: { Image(systemName: "arrow.counterclockwise") }
                        .buttonStyle(.borderless)
                        .help("Reset to defaults")
                }
                if let error {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
            } header: {
                Text("Preset")
            }

            ForEach(EffectLibrary.builtIn) { manifest in
                Section {
                    ForEach(manifest.parameters) { parameter in
                        ParameterRow(parameter: parameter, value: binding(manifest.id, parameter))
                            .disabled(!look.effects.isEnabled(manifest.id))
                    }
                } header: {
                    HStack {
                        Text(manifest.name)
                        Spacer()
                        if manifest.toggleable {
                            Toggle("", isOn: enabledBinding(manifest.id))
                                .toggleStyle(.switch)
                                .controlSize(.mini)
                                .labelsHidden()
                        }
                    }
                    .help(manifest.summary)
                }
            }
        }
        .formStyle(.grouped)
        .fileExporter(isPresented: $exporting,
                      document: PresetDocument(preset: look.currentPreset(named: look.presetName ?? "Custom")),
                      contentType: .json,
                      defaultFilename: "\(look.presetName ?? "Custom").dechart.json") { result in
            if case .failure(let e) = result { error = e.localizedDescription }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            do {
                let url = try result.get()
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                look.load(try ChartPreset(jsonData: Data(contentsOf: url)))
                error = nil
            } catch {
                self.error = "Couldn't load preset: \(error.localizedDescription)"
            }
        }
    }

    private func binding(_ id: String, _ parameter: EffectParameter) -> Binding<EffectValue> {
        Binding(
            get: { look.effects.value(id, parameter.key) ?? parameter.defaultValue },
            set: { look.effects.set($0, id, parameter.key); look.edited() })
    }

    private func enabledBinding(_ id: String) -> Binding<Bool> {
        Binding(
            get: { look.effects.isEnabled(id) },
            set: { look.effects.setEnabled($0, id); look.edited() })
    }
}

/// One control per parameter kind.
private struct ParameterRow: View {
    let parameter: EffectParameter
    @Binding var value: EffectValue

    var body: some View {
        Group {
            switch parameter.kind {
            case .float:
                LabeledContent {
                    HStack {
                        Slider(value: floatBinding, in: (parameter.min ?? 0)...(parameter.max ?? 1))
                        Text(floatBinding.wrappedValue, format: .number.precision(.fractionLength(2)))
                            .font(.caption.monospacedDigit())
                            .frame(width: 36, alignment: .trailing)
                    }
                } label: {
                    Text(parameter.name)
                }
            case .toggle:
                Toggle(parameter.name, isOn: boolBinding)
            case .color:
                ColorPicker(parameter.name, selection: colorBinding, supportsOpacity: true)
            }
        }
        .help(parameter.help)
    }

    private var floatBinding: Binding<Float> {
        Binding(get: { value.floatValue ?? 0 }, set: { value = .float($0) })
    }

    private var boolBinding: Binding<Bool> {
        Binding(get: { value.boolValue ?? false }, set: { value = .toggle($0) })
    }

    private var colorBinding: Binding<Color> {
        Binding(
            get: {
                let c = value.colorValue ?? [1, 1, 1, 1]
                return Color(.sRGB, red: Double(c.x), green: Double(c.y), blue: Double(c.z), opacity: Double(c.w))
            },
            set: {
                let r = $0.resolve(in: EnvironmentValues())
                value = .color([r.red, r.green, r.blue, r.opacity])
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
