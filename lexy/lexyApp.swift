import SwiftUI

@main
struct LexyApp: App {
    @State private var viewModel: LookupViewModel

    init() {
        NSApplication.shared.setActivationPolicy(.accessory)

        let historyService = HistoryService()
        let sources: [DictionarySource] = [
            WiktionarySource(),
            AppleDictionarySource(),
            WikipediaSentencesSource()
        ]
        let service = LookupService(sources: sources, historyService: historyService)
        _viewModel = State(initialValue: LookupViewModel(service: service))
    }

    var body: some Scene {
        MenuBarExtra("Lexy", systemImage: "book.closed") {
            ContentView(viewModel: viewModel)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(viewModel: viewModel)
        }
    }
}
