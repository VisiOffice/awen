import XCTest
@testable import AwenKit

final class AwenKitTests: XCTestCase {
    func testNativeLoginURLBuildsExpectedParams() {
        let base = URL(string: "https://chat.visioffice.app")!
        let url = AwenClient.nativeLoginURL(baseURL: base)
        XCTAssertNotNil(url)
        XCTAssertTrue(url!.absoluteString.contains("/auth/login"))
        XCTAssertTrue(url!.absoluteString.contains("client=native"))
    }

    func testDecodeNativeExchangeResponse() throws {
        let json = """
        {
          "device_token": "awen_dev_abc123",
          "device_token_id": "dtok_01",
          "user": {
            "id": "usr_1",
            "issuer": "https://accounts.visioffice.app",
            "subject": "sub_1",
            "email": "ryan@example.com",
            "display_name": "Ryan"
          },
          "workspaces": [
            {
              "id": "ws_1",
              "slug": "westholme-park",
              "name": "Westholme Park",
              "external_org_id": "org-uuid",
              "role": "owner",
              "created_at": 1700000000
            }
          ]
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(NativeExchangeResponse.self, from: json)
        XCTAssertEqual(decoded.deviceToken, "awen_dev_abc123")
        XCTAssertEqual(decoded.workspaces.first?.slug, "westholme-park")
    }
}
