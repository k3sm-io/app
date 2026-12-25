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

/// WindowButtons places the console window's close, minimize and zoom
/// buttons the way Safari draws them: centred in the strip's row
/// (`TabStripLayout.height`), the first `leading` from the window's leading
/// edge. Without it they sit at the top of a 32 pt title bar, their centre
/// 16 pt from the top and above the strip's centre line. The window applies
/// it (`NSWindow.placeStandardButtons`) after each title-bar layout.
public enum WindowButtons {
    /// The title bar's height once placed: the strip's.
    public static let rowHeight: Double = TabStripLayout.height
    /// The first button's leading edge, Safari's in its 52 pt toolbar row.
    public static let leading: Double = 19

    /// The origin of button `index` (close 0, minimize 1, zoom 2) in the
    /// title bar's coordinates, y from its bottom: `gap` apart, the spacing
    /// AppKit gave them, and centred in the row at `buttonHeight` tall.
    public static func origin(index: Int, gap: Double, buttonHeight: Double) -> (x: Double, y: Double) {
        (leading + Double(index) * gap, (rowHeight - buttonHeight) / 2)
    }
}
