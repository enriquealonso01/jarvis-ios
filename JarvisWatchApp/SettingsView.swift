import SwiftUI

/// The Watch's settings: whether answers are read aloud, whether JARVIS hears how the owner slept, and today's word once read.
struct SettingsView: View {
    private var model: WatchModel { WatchModel.shared }

    var body: some View {
        List {
            Section {
                Toggle(isOn: Binding(get: { model.readsAnswersAloud }, set: { model.setReadsAnswersAloud($0) })) {
                    Text("Read answers aloud")
                }
                Text("After Ask JARVIS, the Watch reads the answer to you.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle(isOn: Binding(get: { model.sleepAware }, set: { model.setSleepAware($0) })) {
                    Text("Sleep-aware JARVIS")
                }
                Text("Each morning the Watch reads last night's sleep and sends JARVIS one word: rested, normal or recover. Nothing else leaves the Watch.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if model.sleepAware {
                Section {
                    if let word = model.todayReadiness {
                        Text("Today: \(word.label)")
                    } else {
                        Text("No sleep data yet")
                    }
                }
            }
        }
        .navigationTitle("Settings")
    }
}

extension WatchReadiness {
    /// The word as the owner reads it.
    var label: String {
        switch self {
        case .rested: return String(localized: "Rested")
        case .normal: return String(localized: "Normal")
        case .recover: return String(localized: "Recover")
        case .unknown: return String(localized: "No sleep data yet")
        }
    }
}
