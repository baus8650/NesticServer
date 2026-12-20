import Foundation
import NIOSSL
import Fluent
import FluentPostgresDriver
import JWT
import Vapor

public func configure(_ app: Application) async throws {
    let configuredSecret = Environment.get("JWT_SECRET")
    if app.environment == .production && (configuredSecret?.utf8.count ?? 0) < 32 {
        throw Abort(.internalServerError, reason: "Set JWT_SECRET to a random secret of at least 32 bytes in production.")
    }
    await app.jwt.keys.add(hmac: HMACKey(from: configuredSecret ?? "local-development-only-change-before-hosting"), digestAlgorithm: .sha256)
    app.passwords.use(.bcrypt)
    app.http.server.configuration.hostname = "0.0.0.0"
    app.http.server.configuration.port = Environment.get("PORT").flatMap(Int.init) ?? 8080
    // The browser client is hosted separately from the API in production. Keep
    // the allowlist explicit: `www` and apex are different browser origins.
    // This middleware must run before auth so even a 401 carries CORS headers.
    let defaultWebOrigins = [
        "https://nestic-app.com",
        "https://www.nestic-app.com",
        "http://localhost:15433",
        "http://127.0.0.1:15433"
    ]
    let configuredWebOrigins = Environment.get("CORS_ALLOWED_ORIGINS")?
        .split(separator: ",")
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
    let allowedWebOrigins = configuredWebOrigins?.isEmpty == false
        ? configuredWebOrigins!
        : defaultWebOrigins
    app.middleware.use(CORSMiddleware(configuration: .init(
        allowedOrigin: .any(allowedWebOrigins),
        allowedMethods: [.GET, .POST, .PUT, .OPTIONS, .DELETE, .PATCH],
        allowedHeaders: [.accept, .authorization, .contentType, .origin, .xRequestedWith]
    )))
    // Subject avatars are compressed on-device before their binary upload to R2.
    app.routes.defaultMaxBodySize = "2mb"

    if let r2Configuration = R2StorageConfiguration() {
        app.r2Storage = R2Storage(configuration: r2Configuration)
        app.r2UsageLimiter = R2UsageLimiter()
        app.lifecycle.use(R2StorageLifecycle())
        app.logger.info("Cloudflare R2 photo storage is configured with usage limits", metadata: ["bucket": .string(r2Configuration.bucket)])
    } else {
        app.logger.warning("Cloudflare R2 photo storage is not configured; subject photo endpoints will return 503")
    }

    _ = app.authRateLimiter

    if let databaseURL = Environment.get("DATABASE_URL") {
        let postgresConfiguration = try postgresConfiguration(for: databaseURL)
        app.databases.use(.postgres(configuration: postgresConfiguration), as: .psql)
    } else {
        let postgresConfiguration = SQLPostgresConfiguration(
            hostname: Environment.get("DATABASE_HOST") ?? "localhost",
            port: Environment.get("DATABASE_PORT").flatMap(Int.init) ?? SQLPostgresConfiguration.ianaPortNumber,
            username: Environment.get("DATABASE_USERNAME") ?? "vapor_username",
            password: Environment.get("DATABASE_PASSWORD") ?? "vapor_password",
            database: Environment.get("DATABASE_NAME") ?? "vapor_database",
            tls: .disable
        )
        app.databases.use(.postgres(configuration: postgresConfiguration), as: .psql)
    }

    app.migrations.add(CreateUsers())
    app.migrations.add(AddAppleIdentity())
    app.migrations.add(AddGoogleIdentity())
    app.migrations.add(AddEmailVerification())
    app.migrations.add(CreateAuthTokens())
    app.migrations.add(CreateDeviceSessions())
    app.migrations.add(CreateNests())
    app.migrations.add(CreateNestMembers())
    app.migrations.add(CreateNestCareLinks())
    app.migrations.add(CreateNestUserSettings())
    app.migrations.add(CreateNestReminders())
    app.migrations.add(CreateNestReminderPreferences())
    app.migrations.add(CreateEntities())
    app.migrations.add(CreateTrackableActions())
    app.migrations.add(AddTrackerSymbols())
    app.migrations.add(AddTrackerColors())
    app.migrations.add(AddTrackerGroups())
    app.migrations.add(CreateActionEvents())
    app.migrations.add(CreateNestForecasts())
    app.migrations.add(AddActionEventMetadata())
    app.migrations.add(AddActionEventPhoto())
    app.migrations.add(AddActionEventHealth())
    app.migrations.add(CreateActionEventPhotos())
    app.migrations.add(AddActionEventPhotoNote())
    app.migrations.add(CreateEntityPinnedActions())
    app.migrations.add(CreateRoutines())
    app.migrations.add(AddRoutineTargets())
    app.migrations.add(AddPerformanceIndexes())
    app.migrations.add(CreateFeedback())
    app.migrations.add(CreateUsageEvents())
    app.migrations.add(AddUsageLocationDetails())
    app.migrations.add(CreatePhotoDeletionJobs())
    app.migrations.add(AddTermsAcceptance())
    app.migrations.add(AddManualProAccess())
    app.migrations.add(AddPrivateTrackers())
    app.migrations.add(AddPrivateRoutines())
    app.migrations.add(AddDoseReminders())
    app.migrations.add(AddReminderScheduleOptions())
    app.migrations.add(AddRoutineReminders())
    app.migrations.add(AddTrackerSharing())
    app.migrations.add(AddReminderDelivery())
    app.migrations.add(ArchiveTrackers())
    app.migrations.add(CreateAdminServices())
    app.migrations.add(CreateSignupActivity())
    app.lifecycle.use(PhotoDeletionLifecycle())
    app.lifecycle.use(UsageRetentionLifecycle())
    // Real deployments and clean local accounts should never receive sample family data.
    if app.environment == .development && Environment.get("SEED_DEMO_DATA") == "true" {
        app.migrations.add(SeedDevelopmentData())
    }
    // Hosted App Review data is opt-in and one-shot. The password is supplied
    // through APP_REVIEW_SEED_PASSWORD and is never stored in source control.
    if Environment.get("SEED_APP_REVIEW_DATA") == "true" {
        app.migrations.add(SeedAppReviewData())
    }
    _ = app.realtimeHub
    try routes(app)
    try feedbackRoutes(app)
    adminServiceRoutes(app)
    try analyticsRoutes(app)
}

private func postgresConfiguration(for databaseURL: String) throws -> SQLPostgresConfiguration {
    guard Environment.get("DATABASE_TLS_MODE")?.lowercased() == "require-unverified" else {
        return try SQLPostgresConfiguration(url: databaseURL)
    }

    guard let url = URL(string: databaseURL),
          let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
          let hostname = components.host,
          hostname.hasSuffix(".railway.internal"),
          let username = components.user?.removingPercentEncoding else {
        throw Abort(.internalServerError, reason: "DATABASE_TLS_MODE=require-unverified requires Railway's private DATABASE_URL.")
    }

    var tlsConfiguration = TLSConfiguration.makeClientConfiguration()
    // Railway's stock Postgres image uses a deployment-local self-signed certificate.
    // Keep the connection encrypted, but do not require a public CA or hostname match.
    tlsConfiguration.certificateVerification = .none
    let tls = try PostgresConnection.Configuration.TLS.require(
        NIOSSLContext(configuration: tlsConfiguration)
    )

    let databasePath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    return SQLPostgresConfiguration(
        hostname: hostname,
        port: components.port ?? SQLPostgresConfiguration.ianaPortNumber,
        username: username,
        password: components.password?.removingPercentEncoding,
        database: databasePath.isEmpty ? nil : databasePath.removingPercentEncoding,
        tls: tls
    )
}
