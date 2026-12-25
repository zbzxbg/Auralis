import Foundation

/// The 9.2.10 "Your Premium" page.
///
/// Unlike the older PlanOverview page, 9.2.10 asks
/// `PamViewService/GetShowValuePlanOverview` and decodes a
/// `spotify.pam.v2.YourPremiumResponse`:
///
///     message YourPremiumResponse {
///       string page_title = 1;
///       string page_subtitle = 2;
///       repeated Section sections = 3;
///     }
///     message Section {
///       string section_id = 1;
///       oneof content {
///         SubscriptionCardProto subscription_card = 2;
///       }
///     }
///     message SubscriptionCardProto {
///       string plan_name = 1;
///       string short_plan_name = 2;
///       string primary_color = 3;
///       string secondary_color = 4;
///     }
///
/// A free account's real reply has no plan to show, so the page cannot render.
/// We answer with the same synthetic plan the older `GetPlanOverview` patch
/// uses. Encoding it by hand keeps this file independent of the generated
/// protobuf sources, which do not include the new ShowValue messages yet.
enum ShowValueYourPremiumResponse {

    static func make(
        pageTitle: String = "Auralis",
        pageSubtitle: String = "Spotify, arranged like Apple Music",
        planName: String = "Auralis",
        shortPlanName: String = "Auralis",
        primaryColor: String = "#FFD2D7",
        secondaryColor: String = "#FFD2D7"
    ) -> Data {
        var card = Data()
        appendString(field: 1, planName, to: &card)
        appendString(field: 2, shortPlanName, to: &card)
        appendString(field: 3, primaryColor, to: &card)
        appendString(field: 4, secondaryColor, to: &card)

        var section = Data()
        appendString(field: 1, "subscription-card", to: &section)
        appendMessage(field: 2, card, to: &section)

        var response = Data()
        appendString(field: 1, pageTitle, to: &response)
        appendString(field: 2, pageSubtitle, to: &response)
        appendMessage(field: 3, section, to: &response)
        return response
    }

    // MARK: - protobuf wire format (only the two wire types this message uses)

    private static func appendVarint(_ input: UInt64, to data: inout Data) {
        var value = input
        repeat {
            var byte = UInt8(value & 0x7f)
            value >>= 7
            if value != 0 { byte |= 0x80 }
            data.append(byte)
        } while value != 0
    }

    private static func appendString(field: Int, _ value: String, to data: inout Data) {
        let bytes = Data(value.utf8)
        appendVarint(UInt64(field << 3 | 2), to: &data)
        appendVarint(UInt64(bytes.count), to: &data)
        data.append(bytes)
    }

    private static func appendMessage(field: Int, _ value: Data, to data: inout Data) {
        appendVarint(UInt64(field << 3 | 2), to: &data)
        appendVarint(UInt64(value.count), to: &data)
        data.append(value)
    }
}
