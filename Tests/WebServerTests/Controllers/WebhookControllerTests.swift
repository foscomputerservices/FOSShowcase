// WebhookControllerTests.swift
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

import Fluent
import FOSTestingVapor
import Foundation
import Testing
import Vapor
import VaporTesting
@testable import WebServer

/// The TradingView webhook, driven in-process against a private in-memory
/// SQLite database (`withFluentTestApp`). No Postgres, no socket, and the
/// secret is handed to the controller, never read from the environment.
///
/// The webhook is not a `ServerRequest`: TradingView posts free text, so these
/// tests use Vapor's own tester and a path.
@Suite("Webhook Controller Tests")
struct WebhookControllerTests {
    // MARK: Accepted alerts

    @Test func tradingView_jsonAlert_isStored() async throws {
        try await withWebhookServer { app, db in
            try await post(alertJSON(), to: app) { response in
                #expect(response.status == .ok)
            }

            let alerts = try await TVAlert.query(on: db).all()
            let alert = try #require(alerts.first)
            #expect(alerts.count == 1)
            #expect(alert.indicator == "gann_swing")
            #expect(alert.signal == "buy")
            #expect(alert.ticker == "NVD")
            #expect(alert.timeframe == "D")
            #expect(alert.price == 12.5)
            #expect(alert.processed == false)
            #expect(alert.receivedAt != nil)
        }
    }

    /// TradingView sends `text/plain` even when the body is JSON.
    @Test func tradingView_jsonAlertAsPlainText_isStored() async throws {
        try await withWebhookServer { app, db in
            try await post(alertJSON(), contentType: "text/plain", to: app) { response in
                #expect(response.status == .ok)
            }
            #expect(try await TVAlert.query(on: db).count() == 1)
        }
    }

    @Test func tradingView_tisAlert_isNormalizedAndStored() async throws {
        let body = """
            ---TIS-ALERT-START---
            secret:\(testSecret)
            {"indicator":"larsson_line","signal":"sell","ticker":"BATS:NVD","timeframe":"240","price":7.25}
            ---TIS-ALERT-END---
            """

        try await withWebhookServer { app, db in
            try await post(body, contentType: "text/plain", to: app) { response in
                #expect(response.status == .ok)
            }

            let alert = try #require(try await TVAlert.query(on: db).first())
            #expect(alert.exchange == "BATS")
            #expect(alert.ticker == "NVD")
            #expect(alert.timeframe == "4H")
            #expect(alert.price == 7.25)
        }
    }

    /// For some symbols TradingView expands the ticker into an object inside
    /// the quotes, which is not valid JSON until it is reduced to the symbol.
    @Test func tradingView_extendedSymbol_isReducedToTheSymbol() async throws {
        let ticker = #"={"currency-id":"USD","symbol":"COINEX:HONEYUSDT"}"#

        try await withWebhookServer { app, db in
            try await post(alertJSON(ticker: ticker), contentType: "text/plain", to: app) { response in
                #expect(response.status == .ok)
            }

            let alert = try #require(try await TVAlert.query(on: db).first())
            #expect(alert.ticker == "COINEX:HONEYUSDT")
        }
    }

    @Test func tradingView_forwardedAddress_isRecorded() async throws {
        try await withWebhookServer { app, db in
            try await post(alertJSON(), forwardedFor: "203.0.113.7", to: app) { response in
                #expect(response.status == .ok)
            }

            let alert = try #require(try await TVAlert.query(on: db).first())
            #expect(alert.sourceIP == "203.0.113.7")
        }
    }

    // MARK: Grace period

    @Test func tradingView_alertCreatedSecondsAgo_isAcknowledgedButNotStored() async throws {
        let createdAt = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-5))

        try await withWebhookServer { app, db in
            try await post(alertJSON(createdAt: createdAt), to: app) { response in
                #expect(response.status == .ok)
            }
            #expect(try await TVAlert.query(on: db).count() == 0)
        }
    }

    @Test func tradingView_alertCreatedAnHourAgo_isStored() async throws {
        let createdAt = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-3600))

        try await withWebhookServer { app, db in
            try await post(alertJSON(createdAt: createdAt), to: app) { response in
                #expect(response.status == .ok)
            }
            #expect(try await TVAlert.query(on: db).count() == 1)
        }
    }

    // MARK: Rejected alerts

    @Test func tradingView_wrongSecret_isRejected() async throws {
        try await withWebhookServer { app, db in
            try await post(alertJSON(secret: "not-the-secret"), to: app) { response in
                #expect(response.status == .unauthorized)
            }
            #expect(try await TVAlert.query(on: db).count() == 0)
        }
    }

    /// A server with no secret configured must accept nothing.
    @Test func tradingView_noSecretConfigured_isRejected() async throws {
        try await withWebhookServer(expectedSecret: nil) { app, db in
            try await post(alertJSON(), to: app) { response in
                #expect(response.status == .unauthorized)
            }
            #expect(try await TVAlert.query(on: db).count() == 0)
        }
    }

    @Test func tradingView_unknownIndicator_isRejected() async throws {
        try await withWebhookServer { app, db in
            try await post(alertJSON(indicator: "not_an_indicator"), to: app) { response in
                #expect(response.status == .badRequest)
            }
            #expect(try await TVAlert.query(on: db).count() == 0)
        }
    }

    @Test(arguments: ["", "hello", "---TIS-ALERT-START--- no secret here {}"])
    func tradingView_malformedBody_isRejected(body: String) async throws {
        try await withWebhookServer { app, db in
            try await post(body, contentType: "text/plain", to: app) { response in
                #expect(response.status == .badRequest)
            }
            #expect(try await TVAlert.query(on: db).count() == 0)
        }
    }
}

// MARK: - Fixtures

private let testSecret = "test-secret"

/// A server hosting only the webhook, with the alert table migrated into a
/// fresh in-memory SQLite database.
private func withWebhookServer(
    expectedSecret: String? = testSecret,
    _ test: @Sendable (Application, any Database) async throws -> Void
) async throws {
    try await withFluentTestApp { app in
        app.migrations.add(CreateTVAlert())
        app.migrations.add(AddTVAlertIndexes())
        try app.register(collection: WebhookController(expectedSecret: expectedSecret))
    } _: { app, db in
        try await test(app, db)
    }
}

private func post(
    _ body: String,
    contentType: String = "application/json",
    forwardedFor: String? = nil,
    to app: Application,
    afterResponse: (TestingHTTPResponse) async throws -> Void
) async throws {
    var headers: HTTPHeaders = ["Content-Type": contentType]
    if let forwardedFor {
        headers.add(name: .xForwardedFor, value: forwardedFor)
    }

    try await app.testing().test(
        .POST,
        "webhooks/tradingview",
        headers: headers,
        body: ByteBuffer(string: body),
        afterResponse: afterResponse
    )
}

private func alertJSON(
    secret: String = testSecret,
    indicator: String = "gann_swing",
    ticker: String = "NVD",
    createdAt: String? = nil
) -> String {
    // Values are inserted as given, not escaped: the extended-symbol test
    // needs TradingView's broken output, which is not valid JSON.
    var fields = [
        #""secret":"\#(secret)""#,
        #""indicator":"\#(indicator)""#,
        #""signal":"buy""#,
        #""ticker":"\#(ticker)""#,
        #""timeframe":"D""#,
        #""price":12.5"#
    ]
    if let createdAt {
        fields.append(#""created_at":"\#(createdAt)""#)
    }
    return "{" + fields.joined(separator: ",") + "}"
}
