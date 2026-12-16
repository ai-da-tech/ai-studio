import Testing
@testable import Kube

@Suite struct KubeEnvironmentTests {
    @Test func production() {
        #expect(KubeEnvironment.classify("prod") == .production)
        #expect(KubeEnvironment.classify("eks-production-eu") == .production)
        #expect(KubeEnvironment.classify("arn:aws:eks:eu-1:1:cluster/prod-eu") == .production)
    }

    @Test func preproductionIsNotProduction() {
        #expect(KubeEnvironment.classify("preprod") == .preproduction)
        #expect(KubeEnvironment.classify("pre-prod") == .preproduction)
        #expect(KubeEnvironment.classify("staging") == .preproduction)
        #expect(KubeEnvironment.classify("nonprod") == nil)
        #expect(KubeEnvironment.classify("non-prod") == nil)
    }

    @Test func testAndDev() {
        #expect(KubeEnvironment.classify("lime-test") == .test)
        #expect(KubeEnvironment.classify("dev") == .test)
    }

    @Test func ambiguousOrWithinWordsSaysNothing() {
        #expect(KubeEnvironment.classify("prod-test") == nil)
        #expect(KubeEnvironment.classify("product") == nil)
        #expect(KubeEnvironment.classify("contest") == nil)
        #expect(KubeEnvironment.classify("devops") == nil)
        #expect(KubeEnvironment.classify(["prod", "dev"]) == nil)
        #expect(KubeEnvironment.classify(["prod", "main"]) == .production)
    }
}
