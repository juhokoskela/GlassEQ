import CryptoKit
import Foundation

public enum EntitlementVerificationError: Error, Equatable, Sendable {
    case tokenTooLarge
    case malformedCompactSerialization
    case invalidBase64URL
    case malformedHeader
    /// The header carries a field this build does not know. A newer app may accept it.
    case unsupportedHeader
    /// The header names an algorithm or type the protocol never used, or has no key ID. No app
    /// should accept it.
    case invalidHeader
    case unknownKeyID
    case invalidSignature
    case malformedClaims
    /// The claim set belongs to a protocol this build does not know: an unknown schema, plan,
    /// release scope, or key. A newer app may accept it.
    case unsupportedClaims
    /// The claims break rules every version of the protocol shares: wrong issuer or audience, a
    /// malformed installation ID, a nonpositive revision, empty identifiers, or an inconsistent
    /// combination. No app should accept it.
    case invalidClaims
    case installationMismatch
    case staleRevision
    case issuedInFuture
    case invalidTimeline
}

public struct EntitlementVerifier: Sendable {
    public static let maximumTokenBytes = 8 * 1_024
    public static let maximumFutureSkewSeconds: Int64 = 5 * 60

    private static let issuer = "https://license.glasseq.app"
    private static let audience = "com.glasseq.app"
    private static let type = "glasseq-entitlement+jwt"
    private static let monthlyGraceSeconds: Int64 = 7 * 24 * 60 * 60

    private let publicKeys: [String: Curve25519.Signing.PublicKey]

    public init(publicKeys: [String: Data]) throws {
        guard publicKeys.keys.allSatisfy({ !$0.isEmpty }) else {
            throw EntitlementVerificationError.unknownKeyID
        }
        do {
            self.publicKeys = try publicKeys.mapValues { try Curve25519.Signing.PublicKey(rawRepresentation: $0) }
        } catch {
            throw EntitlementVerificationError.unknownKeyID
        }
    }

    public func verify(
        _ compactJWS: String,
        installationID: UUID,
        highestAcceptedRevision: Int64?,
        effectiveTime: Int64
    ) throws(EntitlementVerificationError) -> VerifiedEntitlement {
        guard compactJWS.utf8.count <= Self.maximumTokenBytes else {
            throw EntitlementVerificationError.tokenTooLarge
        }

        let parts = compactJWS.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
            parts.allSatisfy({ !$0.isEmpty })
        else {
            throw EntitlementVerificationError.malformedCompactSerialization
        }

        let headerData = try decodeBase64URL(parts[0])
        let keyID = try parseHeader(headerData)
        guard let publicKey = publicKeys[keyID] else {
            throw EntitlementVerificationError.unknownKeyID
        }

        let signature = try decodeBase64URL(parts[2])
        guard signature.count == 64 else {
            throw EntitlementVerificationError.invalidSignature
        }
        let signingInput = Data("\(parts[0]).\(parts[1])".utf8)
        guard publicKey.isValidSignature(signature, for: signingInput) else {
            throw EntitlementVerificationError.invalidSignature
        }

        let payloadData = try decodeBase64URL(parts[1])
        let claims = try parseClaims(
            payloadData,
            installationID: installationID,
            highestAcceptedRevision: highestAcceptedRevision,
            effectiveTime: effectiveTime
        )
        return VerifiedEntitlement(compactJWS: compactJWS, keyID: keyID, claims: claims)
    }

    private func parseHeader(_ data: Data) throws(EntitlementVerificationError) -> String {
        guard let fields = jsonObjectFields(data) else { throw .malformedHeader }
        guard Set(fields.keys) == ["alg", "kid", "typ"] else { throw .unsupportedHeader }
        guard let header = try? JSONDecoder().decode(EntitlementHeader.self, from: data) else {
            throw .malformedHeader
        }
        guard header.alg == "EdDSA",
            header.typ == Self.type,
            !header.kid.isEmpty
        else {
            throw EntitlementVerificationError.invalidHeader
        }
        return header.kid
    }

    private func parseClaims(
        _ data: Data,
        installationID: UUID,
        highestAcceptedRevision: Int64?,
        effectiveTime: Int64
    ) throws(EntitlementVerificationError) -> EntitlementClaims {
        // A string plan is required even on future protocol versions.
        guard let fields = jsonObjectFields(data), let rawPlan = fields["plan"] as? String else {
            throw .malformedClaims
        }
        guard let plan = EntitlementPlan(rawValue: rawPlan) else { throw .unsupportedClaims }
        var keys: Set<String> = [
            "iss", "aud", "sub", "jti", "iat", "schema", "plan", "activation_id",
            "installation_id", "revision", "release_scope", "security_updates_after_expiry",
        ]
        if plan == .monthly {
            keys.formUnion(["billing_state", "billing_period_end", "recovery_until", "refresh_after", "exp"])
        }
        guard Set(fields.keys) == keys else { throw .unsupportedClaims }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let payload = try? decoder.decode(EntitlementPayload.self, from: data) else {
            throw .malformedClaims
        }
        guard let releaseScope = EntitlementReleaseScope(rawValue: payload.releaseScope),
            payload.schema == 1
        else {
            throw EntitlementVerificationError.unsupportedClaims
        }
        guard let claimedInstallationID = UUID(uuidString: payload.installationId),
            payload.iss == Self.issuer,
            payload.aud == Self.audience,
            payload.revision > 0,
            !payload.sub.isEmpty,
            !payload.jti.isEmpty,
            !payload.activationId.isEmpty,
            payload.iat >= 0
        else {
            throw EntitlementVerificationError.invalidClaims
        }

        guard claimedInstallationID == installationID else {
            throw EntitlementVerificationError.installationMismatch
        }
        if let highestAcceptedRevision, payload.revision < highestAcceptedRevision {
            throw EntitlementVerificationError.staleRevision
        }
        let (latestAcceptedIssueTime, overflow) = effectiveTime.addingReportingOverflow(
            Self.maximumFutureSkewSeconds
        )
        guard !overflow, payload.iat <= latestAcceptedIssueTime else {
            throw EntitlementVerificationError.issuedInFuture
        }

        let terms: EntitlementTerms
        switch plan {
        case .perpetualV1:
            guard releaseScope == .v1, !payload.securityUpdatesAfterExpiry else {
                throw EntitlementVerificationError.invalidClaims
            }
            terms = .perpetualV1
        case .monthly:
            terms = .monthly(try monthlyTerms(payload, releaseScope: releaseScope))
        }

        return EntitlementClaims(
            issuer: payload.iss,
            audience: payload.aud,
            licenseID: payload.sub,
            entitlementID: payload.jti,
            issuedAt: payload.iat,
            schema: payload.schema,
            activationID: payload.activationId,
            installationID: claimedInstallationID,
            revision: payload.revision,
            releaseScope: releaseScope,
            securityUpdatesAfterExpiry: payload.securityUpdatesAfterExpiry,
            terms: terms
        )
    }

    private func monthlyTerms(
        _ payload: EntitlementPayload, releaseScope: EntitlementReleaseScope
    ) throws(EntitlementVerificationError) -> MonthlyTerms {
        guard releaseScope == .current,
            let billingStateValue = payload.billingState,
            let billingState = MonthlyBillingState(rawValue: billingStateValue),
            let billingPeriodEnd = payload.billingPeriodEnd,
            let recoveryUntil = payload.recoveryUntil,
            let refreshAfter = payload.refreshAfter,
            let expiresAt = payload.exp,
            billingPeriodEnd >= 0,
            payload.iat <= refreshAfter,
            refreshAfter <= expiresAt,
            recoveryUntil < expiresAt
        else {
            throw EntitlementVerificationError.invalidTimeline
        }

        let (expectedExpiry, overflow) = recoveryUntil.addingReportingOverflow(Self.monthlyGraceSeconds)
        guard !overflow, expiresAt == expectedExpiry else {
            throw EntitlementVerificationError.invalidTimeline
        }

        switch billingState {
        case .active, .recovering, .ending, .lapsed:
            guard billingPeriodEnd <= recoveryUntil else {
                throw EntitlementVerificationError.invalidTimeline
            }
        case .refunded, .chargedBack:
            break
        }

        return MonthlyTerms(
            billingState: billingState,
            billingPeriodEnd: billingPeriodEnd,
            recoveryUntil: recoveryUntil,
            refreshAfter: refreshAfter,
            expiresAt: expiresAt
        )
    }

    private func decodeBase64URL(_ value: Substring) throws(EntitlementVerificationError) -> Data {
        guard
            value.utf8.allSatisfy({ byte in
                (0x41...0x5A).contains(byte)
                    || (0x61...0x7A).contains(byte)
                    || (0x30...0x39).contains(byte)
                    || byte == 0x2D
                    || byte == 0x5F
            }),
            value.utf8.count % 4 != 1
        else {
            throw EntitlementVerificationError.invalidBase64URL
        }

        var encoded = String(value)
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        encoded.append(String(repeating: "=", count: (4 - encoded.count % 4) % 4))
        guard let data = Data(base64Encoded: encoded) else {
            throw EntitlementVerificationError.invalidBase64URL
        }
        return data
    }
}

private struct EntitlementHeader: Decodable {
    let alg: String
    let kid: String
    let typ: String
}

private struct EntitlementPayload: Decodable {
    let iss: String
    let aud: String
    let sub: String
    let jti: String
    let iat: Int64
    let schema: Int64
    let activationId: String
    let installationId: String
    let revision: Int64
    let releaseScope: String
    let securityUpdatesAfterExpiry: Bool
    let billingState: String?
    let billingPeriodEnd: Int64?
    let recoveryUntil: Int64?
    let refreshAfter: Int64?
    let exp: Int64?
}

private func jsonObjectFields(_ data: Data) -> [String: Any]? {
    try? JSONSerialization.jsonObject(with: data) as? [String: Any]
}
