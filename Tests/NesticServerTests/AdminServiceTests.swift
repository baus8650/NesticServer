@testable import NesticServer
import Testing
import VaporTesting
import SQLKit
import JWT
import Fluent

@Suite(.serialized)
struct AdminServiceTests {
    @Test func invalidTransactionAndTokens() async throws {
        #expect(!AdminSignupPush.validToken("../bad"))
        #expect(AdminSignupPush.validToken(String(repeating: "ab", count: 32)))
        let verifier = try ProReporting.verifier()
        if case .valid = await verifier.verifyAndDecodeTransaction(signedTransaction: "bogus") {
            Issue.record("Unsigned transaction accepted")
        }
    }

    @Test(.enabled(if: Environment.get("RUN_DATABASE_TESTS") == "true"))
    func subscriptionCountsAndAccess() async throws {
        let app = try await Application.make(.testing)
        do {
            try await configure(app)
            try await app.autoMigrate()
            let sql = try #require(app.db as? any SQLDatabase)
            let prefix = UUID().uuidString
            let baseline = try await ProReport.read(app.db)
            for (index, values) in [(1,true,false),(1,true,false),(2,true,true),(3,false,false),(4,true,false)].enumerated() {
                let end = Date().addingTimeInterval(index == 4 ? -3600 : 3600)
                try await sql.raw("""
                    INSERT INTO pro_transactions VALUES (\(bind: prefix + "-\(index)"), \(bind: prefix + "-\(values.0)"),
                    NOW(), \(bind: end), \(bind: values.1), \(bind: values.2))
                    """).run()
            }
            let report = try await ProReport.read(app.db)
            #expect(report.activePaid == baseline.activePaid + 1)
            #expect(report.everPaid == baseline.everPaid + 2)
            #expect(report.activeOther == baseline.activeOther + 1)
            try await sql.raw("DELETE FROM pro_transactions WHERE transaction_id LIKE \(bind: prefix + "%")").run()
            let user = User(email: "signup-\(prefix)@example.com", passwordHash: "unused", displayName: "Test", emailVerified: true)
            try await user.save(on: app.db)
            let jwt = try await app.jwt.keys.sign(SessionToken(with: user))
            try await app.testing().test(.PUT, "admin/signup-device", headers: ["Authorization": "Bearer \(jwt)"]) { res async in
                #expect(res.status == .forbidden)
            }
            user.email = "signup-test@example.invalid"
            try await user.save(on: app.db)
            if nesticAdminEmails().contains(user.email), AdminSignupPush.configured {
                let signup = User(email: "new-\(prefix)@example.com", passwordHash: "unused", displayName: "New")
                try await signup.save(on: app.db)
                let signupID = try signup.requireID()
                let recipients = try await AdminSignupPush.saveActivity(account: signupID, db: app.db)
                let adminID = try user.requireID()
                #expect(recipients.contains(adminID))
                let repeated = try await AdminSignupPush.saveActivity(account: signupID, db: app.db)
                #expect(repeated.isEmpty)
                let auth: HTTPHeaders = ["Authorization": "Bearer \(jwt)", "Content-Type": "application/json"]
                for expected in [true, false] {
                    try await app.testing().test(.GET, "admin/signups", headers: auth) { res async throws in
                        struct Item: Codable { let id: UUID; let unread: Bool }
                        let items = try JSONDecoder().decode([Item].self, from: Data(buffer: res.body))
                        #expect(items.first?.id == signupID)
                        #expect(items.first?.unread == expected)
                    }
                    let read = ByteBuffer(string: #"{"ids":["\#(signupID)"]}"#)
                    try await app.testing().test(.PUT, "admin/signups", headers: auth, body: read) { res async in
                        #expect(res.status == .ok)
                    }
                }
                try await signup.delete(on: app.db)
                let persistent = "nestic_device_" + authTokenValue()
                let session = DeviceSession(userID: try user.requireID(), token: persistent)
                try await session.save(on: app.db)
                for credential in [jwt, persistent] {
                    let headers: HTTPHeaders = ["Authorization": "Bearer \(credential)", "Content-Type": "application/json"]
                    for token in [String(repeating: "af", count: 32), ""] {
                        let body = ByteBuffer(string: #"{"token":"\#(token)","sandbox":true}"#)
                        try await app.testing().test(.PUT, "admin/signup-device", headers: headers, body: body) { res async in
                            #expect(res.status == .ok)
                        }
                        let rows = try await sql.raw("SELECT token FROM admin_signup_devices WHERE user_id = \(bind: user.requireID())").all()
                        #expect(rows.count == (token.isEmpty ? 0 : 1))
                    }
                    try await app.testing().test(.GET, "admin/dashboard", headers: headers) { res async throws in
                        #expect(res.status == .ok)
                        let dashboard = try res.content.decode(AdminDashboardResponse.self)
                        #expect(dashboard.proReport.activePaid == baseline.activePaid)
                    }
                }
            }
            try await user.delete(on: app.db)
            try await app.asyncShutdown()
        } catch {
            try await app.asyncShutdown()
            throw error
        }
    }
}
