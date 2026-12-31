import SwiftUI

/// Searchable AutoEq headphone catalogue. Picking a headphone downloads its GraphicEQ correction
/// and installs it as the active headphone correction.
struct AutoEqHeadphoneLibraryView: View {

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var headphones: [AutoEqHeadphone] = []
    @State private var loading = true
    @State private var message: String?
    @State private var applyingPath: String?

    private var filtered: [AutoEqHeadphone] {
        AutoEqHeadphoneCatalog.search(headphones, query: query)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("audio_effects_autoeq_library_search".localized, text: $query)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    if let message {
                        Text(verbatim: message)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                }

                Section {
                    if loading {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("audio_effects_autoeq_library_loading".localized)
                                .foregroundColor(.secondary)
                        }
                    } else if filtered.isEmpty {
                        Text("audio_effects_autoeq_library_empty".localized)
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(filtered) { headphone in
                            headphoneRow(headphone)
                        }
                    }
                }
            }
            .navigationTitle("audio_effects_autoeq_library_title".localized)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("audio_effects_autoeq_library_close".localized) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("audio_effects_autoeq_library_refresh".localized) {
                        load(force: true)
                    }
                }
            }
        }
        .onAppear {
            if headphones.isEmpty { load(force: false) }
        }
    }

    @ViewBuilder
    private func headphoneRow(_ headphone: AutoEqHeadphone) -> some View {
        Button {
            apply(headphone)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: headphone.name)
                        .foregroundColor(.primary)
                        .lineLimit(2)
                    Text(verbatim: headphone.source)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if applyingPath == headphone.path {
                    ProgressView()
                } else if UserDefaults.dspAutoEqName == headphone.name {
                    Image(systemName: "checkmark")
                        .foregroundColor(.accentColor)
                }
            }
        }
        .disabled(applyingPath != nil)
    }

    private func load(force: Bool) {
        if force || headphones.isEmpty { loading = true }
        message = nil
        AutoEqHeadphoneCatalog.loadIndex(forceRefresh: force) { list, error in
            loading = false
            if let list {
                headphones = list
            }
            if let error {
                message = "audio_effects_autoeq_library_offline".localized + " " + error
            }
        }
    }

    private func apply(_ headphone: AutoEqHeadphone) {
        guard applyingPath == nil else { return }
        applyingPath = headphone.path
        message = nil
        AutoEqHeadphoneCatalog.loadGraphicEQ(for: headphone) { text, error in
            applyingPath = nil
            guard let text else {
                message = "audio_effects_autoeq_library_failed".localized + " " + (error ?? "")
                return
            }
            if AudioDSPAutoEq.importGraphicEQ(text: text, name: headphone.name) {
                message = "audio_effects_autoeq_library_applied".localized
            } else {
                message = "audio_effects_autoeq_library_failed".localized
            }
        }
    }
}
