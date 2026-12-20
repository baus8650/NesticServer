import Vapor
import Fluent
import SQLKit
import JWT
import AppStoreServerLibrary

private let bundle = "com.bausch.Nestic-iOS"

struct CreateAdminServices: AsyncMigration {
    func prepare(on db: any Database) async throws {
        guard let sql = db as? any SQLDatabase else { throw Abort(.internalServerError) }
        try await sql.raw("""
            CREATE TABLE IF NOT EXISTS admin_signup_devices (
                session_key TEXT PRIMARY KEY, user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                session_id UUID REFERENCES device_sessions(id) ON DELETE CASCADE, expires_at TIMESTAMPTZ,
                token TEXT UNIQUE NOT NULL, sandbox BOOLEAN NOT NULL)
            """).run()
        try await sql.raw("""
            CREATE TABLE IF NOT EXISTS pro_transactions (
                transaction_id TEXT PRIMARY KEY, original_id TEXT NOT NULL,
                signed_at TIMESTAMPTZ NOT NULL, expires_at TIMESTAMPTZ NOT NULL,
                paid BOOLEAN NOT NULL, revoked BOOLEAN NOT NULL)
            """).run()
    }
    func revert(on db: any Database) async throws {
        guard let sql = db as? any SQLDatabase else { throw Abort(.internalServerError) }
        try await sql.raw("DROP TABLE IF EXISTS admin_signup_devices, pro_transactions").run()
    }
}

struct CreateSignupActivity: AsyncMigration {
    func prepare(on db: any Database) async throws {
        guard let sql = db as? any SQLDatabase else { throw Abort(.internalServerError) }
        try await sql.raw("""
            CREATE TABLE IF NOT EXISTS signup_activity (
                admin_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                account_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(), read_at TIMESTAMPTZ,
                PRIMARY KEY (admin_id, account_id))
            """).run()
    }
    func revert(on db: any Database) async throws {
        try await db.schema("signup_activity").delete()
    }
}

private struct SignupItem: Content {
    let id: UUID
    let displayName: String
    let createdAt: Date
    let unread: Bool
}
private struct SignupRead: Content { let ids: [UUID] }

struct ProReport: Content {
    let activePaid: Int
    let everPaid: Int
    let activeOther: Int

    static func read(_ db: any Database) async throws -> ProReport {
        guard let sql = db as? any SQLDatabase, let row = try await sql.raw("""
            WITH chains AS (
              SELECT original_id, bool_or(paid AND NOT revoked) AS purchased,
                bool_or(paid AND NOT revoked AND expires_at > NOW()) AS active,
                bool_or(NOT revoked AND expires_at > NOW()) AS current_access
              FROM pro_transactions GROUP BY original_id
            )
            SELECT count(*) FILTER (WHERE active) AS active,
                   count(*) FILTER (WHERE purchased) AS purchased,
                   count(*) FILTER (WHERE current_access AND NOT active) AS other
            FROM chains
            """).first() else { throw Abort(.internalServerError) }
        return try .init(activePaid: row.decode(column: "active", as: Int.self),
                         everPaid: row.decode(column: "purchased", as: Int.self),
                         activeOther: row.decode(column: "other", as: Int.self))
    }
}

private struct Ack: Content { let ok: Bool }
private struct DeviceInput: Content { let token: String; let sandbox: Bool }
private struct TransactionInput: Content { let signedTransaction: String }
private struct AppleEvent: Content { let signedPayload: String }

enum ProReporting {
    static func verifier() throws -> SignedDataVerifier {
        let root = try Data(contentsOf: URL(fileURLWithPath: "Resources/AppleRootCA-G3.cer"))
        return try SignedDataVerifier(rootCertificates: [root], bundleId: bundle,
            appAppleId: 6816557578, environment: .production, enableOnlineChecks: true)
    }

    static func record(_ jws: String, verifier: SignedDataVerifier, db: any Database) async throws {
        guard jws.utf8.count <= 32000,
              case .valid(let tx) = await verifier.verifyAndDecodeTransaction(signedTransaction: jws),
              let id = tx.transactionId, let original = tx.originalTransactionId,
              let signed = tx.signedDate, let expires = tx.expiresDate else { throw Abort(.badRequest) }
        guard tx.productId == "com.nestic.predictions.monthly", tx.inAppOwnershipType == .purchased else { return }
        guard let sql = db as? any SQLDatabase else { throw Abort(.internalServerError) }
        // One row per Apple transaction. A late restore must not overwrite a newer refund.
        try await sql.raw("""
            INSERT INTO pro_transactions (transaction_id, original_id, signed_at, expires_at, paid, revoked)
            VALUES (\(bind: id), \(bind: original), \(bind: signed), \(bind: expires),
                    \(bind: (tx.price ?? 0) > 0), \(bind: tx.revocationDate != nil || tx.isUpgraded == true))
            ON CONFLICT (transaction_id) DO UPDATE SET signed_at = EXCLUDED.signed_at,
              expires_at = EXCLUDED.expires_at, paid = EXCLUDED.paid, revoked = EXCLUDED.revoked
            WHERE pro_transactions.signed_at < EXCLUDED.signed_at
            """).run()
    }
}

func adminServiceRoutes(_ app: Application) {
    let secured = app.grouped(NesticSessionAuthenticator(), SessionToken.guardMiddleware())
    secured.get("admin", "signups") { req async throws -> [SignupItem] in
        let id = try await req.requireNesticAdmin().requireID()
        guard let sql = req.db as? any SQLDatabase else { throw Abort(.internalServerError) }
        return try await sql.raw("""
            SELECT a.account_id, u.display_name, a.created_at, a.read_at IS NULL AS unread
            FROM signup_activity a JOIN users u ON u.id = a.account_id
            WHERE a.admin_id = \(bind: id)
            ORDER BY (a.read_at IS NULL) DESC, a.created_at DESC LIMIT 100
            """).all().map { row in
                try SignupItem(id: row.decode(column: "account_id", as: UUID.self),
                               displayName: row.decode(column: "display_name", as: String.self),
                               createdAt: row.decode(column: "created_at", as: Date.self),
                               unread: row.decode(column: "unread", as: Bool.self))
            }
    }
    secured.put("admin", "signups") { req async throws -> Ack in
        let id = try await req.requireNesticAdmin().requireID()
        let input = try req.content.decode(SignupRead.self)
        guard let sql = req.db as? any SQLDatabase, input.ids.count <= 100 else { throw Abort(.badRequest) }
        try await sql.raw("""
            UPDATE signup_activity SET read_at = NOW()
            WHERE admin_id = \(bind: id) AND account_id = ANY(\(bind: input.ids)::uuid[]) AND read_at IS NULL
            """).run()
        return Ack(ok: true)
    }
    secured.put("admin", "signup-device") { req async throws -> Ack in
        _ = try await req.requireNesticAdmin()
        let session = try req.auth.require(SessionToken.self)
        guard let bearer = req.headers.bearerAuthorization?.token,
              let sql = req.db as? any SQLDatabase else { throw Abort(.unauthorized) }
        let key = authTokenHash(bearer)
        let expires: Date? = session.deviceSessionID == nil ? session.expiration.value : nil
        let input = try req.content.decode(DeviceInput.self)
        guard !input.token.isEmpty else {
            try await sql.raw("DELETE FROM admin_signup_devices WHERE session_key = \(bind: key)").run()
            return Ack(ok: true)
        }
        guard AdminSignupPush.validToken(input.token) else { throw Abort(.badRequest) }
        guard AdminSignupPush.configured else { throw Abort(.serviceUnavailable, reason: "Server push credentials are missing.") }
        try await req.db.transaction { db in
            guard let sql = db as? any SQLDatabase else { throw Abort(.internalServerError) }
            try await sql.raw("DELETE FROM admin_signup_devices WHERE token = \(bind: input.token)").run()
            try await sql.raw("""
                INSERT INTO admin_signup_devices (session_key,user_id,session_id,expires_at,token,sandbox)
                VALUES (\(bind: key), \(bind: session.userId), \(bind: session.deviceSessionID),
                        \(bind: expires), \(bind: input.token), \(bind: input.sandbox))
                ON CONFLICT (session_key) DO UPDATE SET token = EXCLUDED.token, sandbox = EXCLUDED.sandbox
                """).run()
        }
        return Ack(ok: true)
    }
    secured.post("pro", "transaction") { req async throws -> Ack in
        let input = try req.content.decode(TransactionInput.self)
        try await ProReporting.record(input.signedTransaction, verifier: ProReporting.verifier(), db: req.db)
        return Ack(ok: true)
    }
    app.on(.POST, "pro", "apple", "notifications", body: .collect(maxSize: "80kb")) { req async throws -> HTTPStatus in
        let input = try req.content.decode(AppleEvent.self)
        let verifier = try ProReporting.verifier()
        guard case .valid(let event) = await verifier.verifyAndDecodeNotification(signedPayload: input.signedPayload)
        else { throw Abort(.badRequest) }
        if let transaction = event.data?.signedTransactionInfo {
            try await ProReporting.record(transaction, verifier: verifier, db: req.db)
        }
        return .ok
    }
}

enum AdminSignupPush {
    private struct Claims: JWTPayload {
        let iss: IssuerClaim
        let iat: IssuedAtClaim
        func verify(using algorithm: some JWTAlgorithm) async throws {}
    }
    static var configured: Bool {
        ["APNS_TEAM_ID","APNS_KEY_ID","APNS_PRIVATE_KEY"].allSatisfy { !(Environment.get($0) ?? "").isEmpty }
    }
    static func validToken(_ value: String) -> Bool {
        (32...512).contains(value.utf8.count) && value.utf8.count.isMultiple(of: 2) && value.allSatisfy { $0.isHexDigit }
    }
    static func saveActivity(account: UUID, db: any Database) async throws -> [UUID] {
        guard let sql = db as? any SQLDatabase else { throw Abort(.internalServerError) }
        return try await sql.raw("""
            INSERT INTO signup_activity (admin_id, account_id)
            SELECT id, \(bind: account) FROM users
            WHERE email_verified AND id <> \(bind: account)
            AND lower(trim(email)) = ANY(\(bind: Array(nesticAdminEmails()))::text[])
            ON CONFLICT DO NOTHING RETURNING admin_id
            """).all().map { try $0.decode(column: "admin_id", as: UUID.self) }
    }

    static func notify(_ req: Request, user: User) async {
        let app = req.application
        do {
            let admins = try await saveActivity(account: user.requireID(), db: req.db)
            guard !admins.isEmpty, app.environment != .testing, configured else { return }
            Task {
                do { try await send(app, admins: admins) }
                catch { app.logger.warning("Could not prepare admin signup push") }
            }
        } catch { app.logger.warning("Could not save admin signup activity") }
    }

    private static func send(_ app: Application, admins: [UUID]) async throws {
        guard let sql = app.db as? any SQLDatabase, let kid = Environment.get("APNS_KEY_ID"),
              let team = Environment.get("APNS_TEAM_ID"), let key = Environment.get("APNS_PRIVATE_KEY") else { return }
        try await sql.raw("DELETE FROM admin_signup_devices WHERE expires_at <= NOW()").run()
        let rows = try await sql.raw("""
            SELECT d.token, d.sandbox, u.email,
                   (SELECT count(*) FROM signup_activity a WHERE a.admin_id = u.id AND a.read_at IS NULL) AS unread
            FROM admin_signup_devices d
            JOIN users u ON u.id = d.user_id
            WHERE u.email_verified = TRUE AND u.id = ANY(\(bind: admins)::uuid[]) AND (d.expires_at IS NULL OR d.expires_at > NOW())
            """).all()
        let keys = JWTKeyCollection()
        let privateKey = try ES256PrivateKey(pem: key.replacingOccurrences(of: "\\n", with: "\n"))
        await keys.add(ecdsa: privateKey, kid: JWKIdentifier(string: kid))
        let jwt = try await keys.sign(Claims(iss: .init(value: team), iat: .init(value: Date())), kid: JWKIdentifier(string: kid))
        for row in rows {
            do {
                let email = try row.decode(column: "email", as: String.self)
                guard nesticAdminEmails().contains(email.lowercased()) else { continue }
                let token = try row.decode(column: "token", as: String.self)
                let sandbox = try row.decode(column: "sandbox", as: Bool.self)
                let host = sandbox ? "api.sandbox.push.apple.com" : "api.push.apple.com"
                var headers = HTTPHeaders()
                headers.bearerAuthorization = .init(token: jwt)
                headers.add(name: "apns-topic", value: bundle)
                headers.add(name: "apns-push-type", value: "alert")
                headers.add(name: "apns-expiration", value: "0")
                let unread = try row.decode(column: "unread", as: Int.self)
                let response = try await app.client.post(URI(string: "https://\(host)/3/device/\(token)"), headers: headers) { request in
                    request.headers.contentType = .json
                    request.body = ByteBuffer(string: #"{"kind":"account_created","aps":{"alert":{"title":"New Nestic account","body":"Tap to see signup activity."},"sound":"default","badge":\#(unread)}}"#)
                }
                if response.status == .gone {
                    try await sql.raw("DELETE FROM admin_signup_devices WHERE token = \(bind: token)").run()
                } else if response.status != .ok {
                    app.logger.warning("Signup push rejected with status \(response.status.code)")
                }
            } catch { app.logger.warning("Signup push delivery failed") }
        }
    }
}

