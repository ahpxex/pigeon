import Foundation

let harness = Harness()
activityHooksTests(harness)
codexFeatureFlagTests(harness)
interactiveRequestsTests(harness)

print("\n\(harness.passes) passed, \(harness.failures) failed")
exit(harness.failures == 0 ? 0 : 1)
