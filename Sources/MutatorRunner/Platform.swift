import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// What differs between Apple platforms and Linux in the system interfaces that the tool uses.
#if canImport(Darwin)
/// `posix_spawn`'s attribute and file-action objects: pointers on Apple platforms, structures in glibc.
typealias SpawnAttributes = posix_spawnattr_t?
typealias SpawnFileActions = posix_spawn_file_actions_t?
func newSpawnAttributes() -> SpawnAttributes { nil }
func newSpawnFileActions() -> SpawnFileActions { nil }
#else
typealias SpawnAttributes = posix_spawnattr_t
typealias SpawnFileActions = posix_spawn_file_actions_t
func newSpawnAttributes() -> SpawnAttributes { posix_spawnattr_t() }
func newSpawnFileActions() -> SpawnFileActions { posix_spawn_file_actions_t() }
#endif

enum Platform {
    /// `kill(2)`, also where a method of the same name is in scope.
    @discardableResult
    static func signal(_ pid: pid_t, _ signal: Int32) -> Int32 {
        #if canImport(Darwin)
        Darwin.kill(pid, signal)
        #else
        Glibc.kill(pid, signal)
        #endif
    }

    /// Whether a number that JSONSerialization or PropertyListSerialization returned is a Boolean (`true`/`false`
    /// rather than 1/0).
    static func isBoolean(_ number: NSNumber) -> Bool {
        #if canImport(CoreFoundation) && canImport(Darwin)
        return CFGetTypeID(number) == CFBooleanGetTypeID()
        #else
        return String(cString: number.objCType) == "c" && (number.int8Value == 0 || number.int8Value == 1)
        #endif
    }

    /// Copies a file as a clone where the file system can (APFS), else as a plain copy.
    static func cloneOrCopy(_ source: URL, to target: URL) throws {
        #if canImport(Darwin)
        if clonefile(source.path, target.path, UInt32(CLONE_NOFOLLOW)) == 0 { return }
        #endif
        try FileManager.default.copyItem(at: source, to: target)
    }
}
