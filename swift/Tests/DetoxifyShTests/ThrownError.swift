import DetoxifySh

// `#expect(throws:)` hands back the error it caught only from Swift 6.1, and these tests are
// also built with 6.0. So a test that looks at the error catches it with these.

/// The `DetoxifyError` the call throws; nil if it throws something else, or nothing.
func thrownError<T>(_ body: () async throws -> T) async -> DetoxifyError? {
    do {
        _ = try await body()
        return nil
    } catch {
        return error as? DetoxifyError
    }
}

/// The same, for a call that does not wait.
func thrownErrorNow<T>(_ body: () throws -> T) -> DetoxifyError? {
    do {
        _ = try body()
        return nil
    } catch {
        return error as? DetoxifyError
    }
}
