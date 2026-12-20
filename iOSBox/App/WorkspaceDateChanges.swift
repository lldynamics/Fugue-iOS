import Combine
import Foundation
import UIKit

extension NotificationCenter {
    /// Calendar notifications can arrive on a background thread at midnight.
    @MainActor
    var workspaceDateChanges: some Combine.Publisher<Notification, Never> {
        publisher(for: .NSCalendarDayChanged)
            .merge(with: publisher(for: UIApplication.significantTimeChangeNotification))
            .receive(on: RunLoop.main)
    }
}
