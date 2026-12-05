import SwiftUI

@main
struct TapTrailApp: App {
    @State private var model = LedgerModel()
    @AppStorage(LedgerTimeZone.settingsKey) private var timeZone = LedgerTimeZone.system

    var body: some Scene {
        WindowGroup {
            LedgerView(model: model)
                .environment(\.calendar, timeZone.calendar)
                .environment(\.timeZone, timeZone.timeZone)
                .preferredColorScheme(.dark)
                .tint(TapPalette.mint)
        }
    }
}

enum TapPalette {
    static let ink = Color(red: 0.047, green: 0.086, blue: 0.141)
    static let surface = Color(red: 0.086, green: 0.145, blue: 0.205)
    static let mint = Color(red: 0.62, green: 0.97, blue: 0.80)
    static let faded = Color(red: 0.69, green: 0.77, blue: 0.83)
    static let amber = Color(red: 1, green: 0.81, blue: 0.61)
}
