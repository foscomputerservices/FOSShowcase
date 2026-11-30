// LandingPageRequestTests.swift
//
// Copyright 2026 FOS Computer Services, LLC
//
// Licensed under the Apache License, Version 2.0 (the  License);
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

import FOSFoundation
import FOSMVVM
import FOSTestingVapor
import Foundation
import Testing
import Vapor
import VaporTesting
import ViewModels
@testable import WebServer

/// Serves ``LandingPageRequest`` through the server exactly as `configure(_:)`
/// wires it: the real routes, the real YAML, no network and no Postgres.
///
/// The assertions are on behavior, not on copy: the page's wording lives in
/// YAML and changes freely, so no test here names a particular sentence.
@Suite("LandingPage Request Tests")
struct LandingPageRequestTests {
    @Test(arguments: ["en", "es", "fr"])
    func viewModelRequest_success(localeId: String) async throws {
        try await withConfiguredServer { app in
            let locale = Locale(identifier: localeId)

            try await app.testing().test(LandingPageRequest(), locale: locale) { response in
                #expect(response.status == .ok)
                #expect(response.error == nil)

                let viewModel = try #require(response.body)
                #expect(try !viewModel.pageTitle.localizedString.isEmpty)
                #expect(try !viewModel.banner.subtitle.localizedString.isEmpty)
                #expect(try !viewModel.about.title.localizedString.isEmpty)
            }
        }
    }

    @Test func viewModelRequest_localizesPerLocale() async throws {
        try await withConfiguredServer { app in
            var titles: [String: String] = [:]

            for localeId in ["en", "es", "fr"] {
                try await app.testing().test(
                    LandingPageRequest(),
                    locale: Locale(identifier: localeId)
                ) { response in
                    titles[localeId] = try response.body?.about.title.localizedString
                }
            }

            #expect(titles.count == 3)
            #expect(Set(titles.values).count == 3, "each locale must serve its own text: \(titles)")
        }
    }
}

/// Boots the server through its own `configure(_:)`.
///
/// `withFluentTestApp` supplies the application lifecycle (async boot,
/// guaranteed shutdown). In a debug build `configure(_:)` sets up no database,
/// so nothing here reaches Postgres.
private func withConfiguredServer(
    _ test: @Sendable (Application) async throws -> Void
) async throws {
    try await withFluentTestApp { app in
        try await WebServer.configure(app)
    } _: { app, _ in
        try await test(app)
    }
}
