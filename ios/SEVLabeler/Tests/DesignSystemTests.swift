internal import Testing

@testable import SEVLabeler

@Suite("Design system labels")
struct DesignSystemTests {
  @Test
  func `partial clip is labelled as recording up to the alert`() {
    #expect(ClipStatus.partial.displayName == "Clip up to alert")
  }
}
