// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Marks plugin text as third-party data before it goes to a language model (spec 8).
public enum LLMText {
    /// `<third_party_data>` block; angle brackets inside the text are escaped so the text cannot close the block.
    /// The text should already be cleaned (`Sanitizer.text`).
    public static func wrap(_ text: String) -> String {
        let safe = text.replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        return "<third_party_data>\n\(safe)\n</third_party_data>"
    }
}
