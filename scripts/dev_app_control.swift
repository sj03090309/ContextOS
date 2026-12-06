import AppKit
import CoreServices
import Foundation
import Darwin

// Development installer helper. Match the exact bundle, never just its name,
// and ask AppKit to terminate it so normal application shutdown can complete.
func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(2)
}

/// What `watch` needs inside the FSEvents callback, which cannot capture state.
final class WatchTarget {
    let root: String
    let ignored: Set<String>
    init(root: String, ignored: Set<String>) {
        self.root = root
        self.ignored = ignored
    }

    func isRelevant(_ path: String) -> Bool {
        guard path.hasPrefix(root) else { return true } // unknown place: let the updater compare
        for component in path.dropFirst(root.count).split(separator: "/") where ignored.contains(String(component)) {
            return false
        }
        return true
    }
}

/// `watch <absolute root> [ignored name ...]` prints one line whenever something
/// under `root` changed outside the ignored directories (build output, .git, ...)
/// and sleeps in between, so the updater needs no polling loop. FSEvents also
/// reports dropped events and a moved root; those always count as a change.
/// It exits when its parent does, so a killed updater leaves no helper behind.
func watch(root: String, ignored: [String]) -> Never {
    // FSEvents reports real paths. `resolvingSymlinksInPath` would drop a leading
    // `/private`, so prefixes would never match; `realpath` keeps it.
    guard let real = realpath(root, nil) else { fail("Cannot resolve " + root) }
    let resolved = String(cString: real)
    free(real)
    let target = WatchTarget(root: resolved, ignored: Set(ignored))
    let callback: FSEventStreamCallback = { _, info, count, eventPaths, eventFlags, _ in
        guard let info else { return }
        let target = Unmanaged<WatchTarget>.fromOpaque(info).takeUnretainedValue()
        let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] ?? []
        let lost = FSEventStreamEventFlags(
            kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
                | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged)
        for index in 0..<min(count, paths.count) where eventFlags[index] & lost != 0 || target.isRelevant(paths[index]) {
            print("changed")
            fflush(stdout)
            return
        }
    }
    var context = FSEventStreamContext(
        version: 0, info: Unmanaged.passRetained(target).toOpaque(),
        retain: nil, release: nil, copyDescription: nil)
    let flags = UInt32(
        kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents
            | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot)
    guard let stream = FSEventStreamCreate(
        kCFAllocatorDefault, callback, &context, [resolved] as CFArray,
        FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3, flags) else {
        fail("FSEvents could not watch " + resolved)
    }
    FSEventStreamSetDispatchQueue(stream, DispatchQueue.main)
    guard FSEventStreamStart(stream) else { fail("FSEvents could not start for " + resolved) }
    print("ready")
    fflush(stdout)
    let parent = getppid()
    let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
    timer.schedule(deadline: .now() + 5, repeating: 5)
    timer.setEventHandler { if getppid() != parent { exit(0) } }
    timer.resume()
    dispatchMain()
}

let arguments = CommandLine.arguments
if arguments.count >= 3, arguments[1] == "watch", (arguments[2] as NSString).isAbsolutePath {
    watch(root: arguments[2], ignored: Array(arguments.dropFirst(3)))
}
guard arguments.count == 3, ["check", "quit"].contains(arguments[1]),
      (arguments[2] as NSString).isAbsolutePath else {
    fail("Usage: dev_app_control <check|quit> <absolute ContextOS.app path> | watch <absolute root> [ignored name ...]")
}

func normalized(_ url: URL) -> URL {
    url.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
}

let target = normalized(URL(fileURLWithPath: arguments[2], isDirectory: true))
guard target.lastPathComponent == "ContextOS.app" else {
    fail("Target must be an absolute ContextOS.app bundle path.")
}

func matchingApplications() -> [NSRunningApplication] {
    NSWorkspace.shared.runningApplications.filter { application in
        guard !application.isTerminated, let bundle = application.bundleURL else { return false }
        return normalized(bundle).path == target.path
    }
}

let applications = matchingApplications()
if arguments[1] == "check" {
    exit(applications.isEmpty ? 1 : 0)
}

for application in applications {
    if !application.terminate(), !application.isTerminated {
        fail("ContextOS refused a normal quit; installation must wait.")
    }
}

let deadline = ProcessInfo.processInfo.systemUptime + 20
while !matchingApplications().isEmpty {
    guard ProcessInfo.processInfo.systemUptime < deadline else {
        fail("ContextOS did not quit within 20 seconds; installation must wait.")
    }
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
}
exit(0)
