// Copyright 2026 Link Dupont
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import AppIntents

/// Relay's Focus filter: added to a Focus in System Settings › Focus, it
/// shows the user as unavailable on Matrix while that Focus is on, if
/// they've allowed sharing Focus status in Relay's settings.
///
/// The system runs this with the filter's settings when the Focus turns
/// on, and with the defaults (`showsUnavailable` false) when it turns off.
struct RelayFocusFilter: SetFocusFilterIntent {
    static let title: LocalizedStringResource = LocalizedStringResource(
        "Set Matrix Status", comment: "Focus filter title in System Settings")
    static let description = IntentDescription(LocalizedStringResource(
        "While this Focus is on, show you as unavailable to people in your Matrix rooms. Requires Share Focus Status in Relay's settings.",
        comment: "Focus filter description in System Settings"))

    @Parameter(
        title: LocalizedStringResource("Show as Unavailable", comment: "Focus filter option"),
        default: false)
    var showsUnavailable: Bool

    @Parameter(title: LocalizedStringResource(
        "Status Message", comment: "Focus filter option: the Matrix status message to show"))
    var statusMessage: String?

    @Dependency private var client: RelayClient

    var displayRepresentation: DisplayRepresentation {
        guard showsUnavailable else {
            return DisplayRepresentation(title: LocalizedStringResource(
                "Status Unchanged", comment: "Focus filter summary: Matrix status left as is"))
        }
        return DisplayRepresentation(
            title: LocalizedStringResource(
                "Unavailable on Matrix", comment: "Focus filter summary: shown as unavailable"),
            subtitle: statusMessage.map { LocalizedStringResource(stringLiteral: $0) })
    }

    /// Adding the filter suggests showing as unavailable, so the filter
    /// does something without further setup.
    static func suggestedFocusFilters(for context: FocusFilterSuggestionContext) async -> [RelayFocusFilter] {
        let filter = RelayFocusFilter()
        filter.showsUnavailable = true
        return [filter]
    }

    func perform() async throws -> some IntentResult {
        await client.applyFocusPresence(isFocused: showsUnavailable, statusMessage: statusMessage)
        return .result()
    }
}
