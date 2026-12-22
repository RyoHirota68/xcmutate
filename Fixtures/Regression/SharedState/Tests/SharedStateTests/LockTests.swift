import Foundation
import XCTest

/// A test that uses a resource with a fixed name for a moment, like a test that listens on a fixed port: two test
/// processes on one Mac cannot both hold it. The file is in the folder that `XCMUTATE_REGRESSION_TMPDIR` names
/// (scripts/verify-regressions.sh makes one for each of its runs: the processes of one run share it, those of another
/// run do not), or else in the temporary folder.
final class LockTests: XCTestCase {
    func testExclusiveResource() throws {
        let folder = ProcessInfo.processInfo.environment["XCMUTATE_REGRESSION_TMPDIR", default: NSTemporaryDirectory()]
        let path = (folder as NSString).appendingPathComponent("xcmutate-regression-shared.lock")
        let descriptor = open(path, O_CREAT | O_EXCL | O_WRONLY, 0o644)
        XCTAssertGreaterThanOrEqual(descriptor, 0, "the resource is in use by another process")
        guard descriptor >= 0 else { return }
        Thread.sleep(forTimeInterval: 0.7)
        close(descriptor)
        unlink(path)
    }
}
