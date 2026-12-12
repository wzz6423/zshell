@MainActor
final class SettingsWindowController {
    enum Category { case updates }
    static let shared = SettingsWindowController()
    private(set) var presentations = 0
    func show(category: Category) { presentations += 1 }
}

@MainActor
final class UpdateCompletionNoticeController {
    static let shared = UpdateCompletionNoticeController()
    func show() {}
}
