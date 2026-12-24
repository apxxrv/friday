import Foundation

await splitterTests()
await numberTests()
await cleanupTests()
await shapeTests()
await stutterTests()
await failoverTests()
await alignmentTests()
await sessionTests()
await wordEndTests()
await faithfulnessTests()
await correctionTests()
await termReviewTests()
await composeSessionTests()
await composeRoutingTests()
await reviewScheduleTests()
await screenTests()
await privacyTests()
await pillTests()

let count = await checks.count
let failures = await checks.failures
print("\(count) checks, \(failures.count) failed")
exit(failures.isEmpty ? 0 : 1)
