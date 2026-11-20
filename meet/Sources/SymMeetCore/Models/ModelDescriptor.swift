import Foundation

public struct ModelDescriptor: Codable, Equatable, Hashable, Sendable {
  public let id: String
  public let engineID: String
  public let displayName: String
  public let source: String
  public let license: String
  public let expectedSizeBytes: Int64
  public let expectedSHA256: String?
  public let upstreamRevision: String
  public let supportedArchitectures: [String]

  public init(
    id: String,
    engineID: String,
    displayName: String,
    source: String,
    license: String,
    expectedSizeBytes: Int64,
    expectedSHA256: String? = nil,
    upstreamRevision: String,
    supportedArchitectures: [String]
  ) {
    self.id = id
    self.engineID = engineID
    self.displayName = displayName
    self.source = source
    self.license = license
    self.expectedSizeBytes = expectedSizeBytes
    self.expectedSHA256 = expectedSHA256
    self.upstreamRevision = upstreamRevision
    self.supportedArchitectures = supportedArchitectures
  }

  private enum CodingKeys: String, CodingKey {
    case id
    case engineID = "engine_id"
    case displayName = "display_name"
    case source
    case license
    case expectedSizeBytes = "expected_size_bytes"
    case expectedSHA256 = "expected_sha256"
    case upstreamRevision = "upstream_revision"
    case supportedArchitectures = "supported_architectures"
  }
}

/// The proof that `ModelStore` hashed a model's payload and found it intact. Only `ModelStore.verify`
/// and `ModelStore.publish` (which ends in a verify) create one: the initializer is internal, the type
/// is not `Codable`, and `ModelStore.list()` returns presence-only `ModelRecord`s. The compiler enforces
/// the difference: the verified initializer of `WhisperKitEngine` takes this type, so a `list()` record
/// does not build there.
public struct VerifiedModelRecord: Equatable, Sendable {
  public let descriptor: ModelDescriptor
  public let installedAt: Date?
  public let sha256: String?

  /// Always installed: a record of a model that failed the check is never created.
  public var status: ModelStatus { .installed }

  internal init(descriptor: ModelDescriptor, installedAt: Date?, sha256: String?) {
    self.descriptor = descriptor
    self.installedAt = installedAt
    self.sha256 = sha256
  }
}

public enum ModelStatus: String, Codable, CaseIterable, Sendable {
  case available
  case installed
  case downloading
  case corrupt
  case incompatible
}

public struct ModelRecord: Codable, Equatable, Sendable {
  public let descriptor: ModelDescriptor
  public let status: ModelStatus
  public let installedAt: Date?
  public let sha256: String?

  public init(
    descriptor: ModelDescriptor,
    status: ModelStatus,
    installedAt: Date? = nil,
    sha256: String? = nil
  ) {
    self.descriptor = descriptor
    self.status = status
    self.installedAt = installedAt
    self.sha256 = sha256
  }

  private enum CodingKeys: String, CodingKey {
    case descriptor
    case status
    case installedAt = "installed_at"
    case sha256
  }
}
