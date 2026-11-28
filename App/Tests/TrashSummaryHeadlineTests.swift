import Foundation
import Testing
@testable import MacManage

@Suite("TrashSummary.headline — every branch")
struct TrashSummaryHeadlineTests {

    @Test("All-success singular and plural")
    func successBranch() {
        #expect(TrashSummary(successCount: 1, failureCount: 0, firstFailureReason: nil).headline == "Deleted 1 item")
        #expect(TrashSummary(successCount: 4, failureCount: 0, firstFailureReason: nil).headline == "Deleted 4 items")
    }

    @Test("All-failure singular and plural")
    func failureBranch() {
        let one = TrashSummary(successCount: 0, failureCount: 1, firstFailureReason: .permissionDenied)
        #expect(one.headline == "Failed to delete 1 item")
        let many = TrashSummary(successCount: 0, failureCount: 2, firstFailureReason: .permissionDenied)
        #expect(many.headline == "Failed to delete 2 items")
    }

    @Test("A guard refusal says the folder is protected")
    func refusedBranch() {
        let refused = TrashSummary(successCount: 0, failureCount: 1, firstFailureReason: .refused)
        #expect(refused.headline == "Refused: that folder is protected")
    }

    @Test("Mixed success and failure")
    func mixedBranch() {
        let mixed = TrashSummary(successCount: 2, failureCount: 1, firstFailureReason: .other)
        #expect(mixed.headline == "Deleted 2, failed 1")
    }
}
