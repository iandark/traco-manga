import Darwin
import Dispatch

// Runs a program, the server's Java, and ends it when the app ends, also by a crash: macOS has no
// way to ask that a child dies with its parent. The app holds the other end of the standard input,
// which closes by itself however the app ends.
//
// Both are in the sandbox of the app, as every process that it starts: the supervisor has no permissions of
// its own to declare it, because Xcode adds others in the tests, and macOS ends a program that has them all.
//
// usage: Supervisor PROGRAM ARGUMENT...      (its output goes to the output of the supervisor)

/// Time for the server to close its database before it is killed.
let patience = DispatchTimeInterval.seconds(10)

let arguments = Array(CommandLine.arguments.dropFirst())
guard let program = arguments.first else { exit(64) }

var actions: posix_spawn_file_actions_t?
posix_spawn_file_actions_init(&actions)
posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
posix_spawn_file_actions_addinherit_np(&actions, STDOUT_FILENO)
posix_spawn_file_actions_addinherit_np(&actions, STDERR_FILENO)
var attributes: posix_spawnattr_t?
posix_spawnattr_init(&attributes)
posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))

var child: pid_t = 0
let error = posix_spawn(&child, program, &actions, &attributes, arguments.map { strdup($0) } + [nil], environ)
guard error == 0 else {
    fputs("Supervisor: \(program): \(String(cString: strerror(error)))\n", stderr)
    exit(127)
}
let pid = child

func stop() {
    kill(pid, SIGTERM)
    DispatchQueue.main.asyncAfter(deadline: .now() + patience) { kill(pid, SIGKILL) }
}

// The child ended: so does the supervisor, with the same status.
let ended = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
ended.setEventHandler {
    var status: Int32 = 0
    waitpid(pid, &status, 0)
    let signal = status & 0x7f
    exit(signal == 0 ? (status >> 8) & 0xff : 128 + signal)
}
ended.activate()

let input = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO, queue: .main)
input.setEventHandler {
    var byte: UInt8 = 0
    guard read(STDIN_FILENO, &byte, 1) <= 0 else { return }
    input.cancel()
    stop()
}
input.activate()

// Ended by someone else: the child does not stay behind.
signal(SIGTERM, SIG_IGN)
let terminated = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
terminated.setEventHandler(handler: stop)
terminated.activate()

dispatchMain()
