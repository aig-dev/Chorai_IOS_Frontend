public protocol CoreNotificationServing: Sendable {
    func notifications(page: Int, perPage: Int) async throws -> NotificationPage
    func markAllRead() async throws
    func markRead(notificationID: String) async throws
}
