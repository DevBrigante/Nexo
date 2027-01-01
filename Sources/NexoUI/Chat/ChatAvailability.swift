import NexoProtocol

extension AppChannel {
    /// Chat is only in the apps that are not the one that people use, until all of it was seen working on a Mac. This is the one
    /// place that says so: with false there is nothing of it in the window, in the menus or in the keys.
    var showsChat: Bool { self != .production }
}
