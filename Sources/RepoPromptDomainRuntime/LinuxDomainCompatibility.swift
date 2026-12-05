#if os(Linux)
    import Foundation
    import Glibc
    import RepoPromptC

    extension stat {
        var st_mtimespec: timespec { st_mtim }
        var st_ctimespec: timespec { st_ctim }
    }

    var O_SEARCH: Int32 { rp_directory_search_flags() }

    final class OSAllocatedUnfairLock<State>: @unchecked Sendable {
        private let lock = NSLock()
        private var state: State

        init(initialState: State) {
            state = initialState
        }

        func withLock<Result>(_ body: (inout State) throws -> Result) rethrows -> Result {
            try lock.withLock { try body(&state) }
        }
    }
#endif
