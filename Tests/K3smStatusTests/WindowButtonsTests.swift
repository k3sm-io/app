/*
Copyright The k3sm Authors.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

import Testing
@testable import K3smStatus

@Suite("the console window's buttons")
struct WindowButtonsTests {
    @Test("they sit centred in the strip's row, Safari's 19 pt from the edge")
    func centredInTheStripRow() {
        let close = WindowButtons.origin(index: 0, gap: 23, buttonHeight: 14)
        #expect(close.x == 19)
        // y counts from the row's bottom: the centre is half the row from the top.
        #expect(WindowButtons.rowHeight - (close.y + 7) == TabStripLayout.height / 2)
        let zoom = WindowButtons.origin(index: 2, gap: 23, buttonHeight: 14)
        #expect(zoom.x == 65 && zoom.y == close.y)
        // The zoom button's edge stays inside the strip's fallback.
        #expect(zoom.x + 14 <= TabStripLayout.windowButtonsFallback)
    }

    @Test("the appearance button cycles System, Light, Dark")
    func appearanceCycles() {
        #expect(AppAppearance.system.next == .light)
        #expect(AppAppearance.light.next == .dark)
        #expect(AppAppearance.dark.next == .system)
        #expect(Set(AppAppearance.allCases.map(\.symbol)).count == AppAppearance.allCases.count)
        for current in AppAppearance.allCases {
            #expect(Help.Strip.all.contains(Help.Strip.appearance(current)))
            #expect(HelpStandard.problems(Help.Strip.appearance(current)).isEmpty)
        }
    }
}
