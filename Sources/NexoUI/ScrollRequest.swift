/// What a panel brings into view, each time that it is asked.
struct ScrollRequest<Target: Hashable>: Equatable {
    private(set) var count = 0
    private(set) var target: Target?

    mutating func ask(for target: Target) {
        count += 1
        self.target = target
    }
}
