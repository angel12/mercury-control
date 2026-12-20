import MercuryCore
import Testing

@Suite struct EgressPolicyTests {
    @Test(arguments: [ModelLocality.managedLocal, .loopback, .network(host: "fixture")])
    func consentMatrix(_ destination: ModelLocality) {
        for network in [false, true] {
            for images in [false, true] {
                let textAllowed = EgressPolicy.permits(destination, networkConsent: network, image: false, imageConsent: images)
                let imageAllowed = EgressPolicy.permits(destination, networkConsent: network, image: true, imageConsent: images)
                switch destination {
                case .managedLocal, .loopback:
                    #expect(textAllowed)
                    #expect(imageAllowed == images)
                case .network:
                    #expect(textAllowed == network)
                    #expect(!imageAllowed)
                }
            }
        }
    }
}
