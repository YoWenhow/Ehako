/// A live value shared by a test and its deferred main-actor callbacks.
@MainActor final class TestValue<Value> {
    var value: Value
    init(_ value: Value) { self.value = value }
}
