// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Written by scripts/branding.py from branding.toml: change that file, not this one.
public enum Branding {
    /// The application's name where its bundle gives none.
    public static let applicationName = "iDroid Emu"
    /// The word for the application where a name is one.
    public static let brand = "iDroid"
    /// The project's page.
    public static let projectPage = URL(string: "https://github.com/iemu-app/iDroid")!
}
