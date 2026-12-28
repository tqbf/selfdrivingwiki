#if os(macOS)
import Foundation
import SwiftProtobuf
import Testing

import WikiAPIContract
import WikiAPIGRPC

/// Descriptor-level contract suite for the wiki.api.v1 application protocol
/// (plans/application-protocol-v1.md). The committed baseline descriptor
/// (`Protocol/wiki-api/baseline/image.json`, a plain FileDescriptorSet in
/// JSON) is the source of truth: every check here reads the descriptor, so
/// an edit to the schemas that changes the contract without regenerating
/// the baseline fails these tests, and so does a baseline that no longer
/// matches what the plan froze.
///
/// The suite also pins the service-stub split of
/// plans/single-application-api.md Phase 2: the generated WikiApi client
/// declares exactly the operations of service.proto, the generated tree
/// holds exactly one stub file, and the WikiAPIGRPC target — not
/// WikiAPIContract — owns the gRPC dependencies in Package.swift.
@Suite("Wiki API contract")
struct WikiAPIContractTests {

    // MARK: - Locations

    static func repoRoot() -> URL {
        // Same locator the app-daemon proto coverage suite uses.
        AppDaemonProtoCoverageTests.repoRoot()
    }

    static func baselineDescriptorJSONPath() -> URL {
        repoRoot().appendingPathComponent("Protocol/wiki-api/baseline/image.json")
    }

    static func contractDocumentPath() -> URL {
        repoRoot().appendingPathComponent("plans/application-protocol-v1.md")
    }

    static func protoDirectory() -> URL {
        repoRoot().appendingPathComponent("Protocol/wiki-api/proto/wiki/api/v1")
    }

    // MARK: - Descriptor loading

    static func loadDescriptorSet() throws -> Google_Protobuf_FileDescriptorSet {
        let text = try String(contentsOf: baselineDescriptorJSONPath(), encoding: .utf8)
        return try Google_Protobuf_FileDescriptorSet(jsonString: text)
    }

    private struct ContractViolation: Error, Equatable {
        let reason: String
    }

    /// Index over one FileDescriptorSet: wiki.api.v1 messages and enums by
    /// full name, plus the (single) WikiApi service.
    private struct SchemaIndex {
        let messages: [String: Google_Protobuf_DescriptorProto]
        let enums: [String: Google_Protobuf_EnumDescriptorProto]
        let services: [Google_Protobuf_ServiceDescriptorProto]
        let methods: [Google_Protobuf_MethodDescriptorProto]

        init(_ set: Google_Protobuf_FileDescriptorSet) {
            var messages: [String: Google_Protobuf_DescriptorProto] = [:]
            var enums: [String: Google_Protobuf_EnumDescriptorProto] = [:]
            var services: [Google_Protobuf_ServiceDescriptorProto] = []
            var methods: [Google_Protobuf_MethodDescriptorProto] = []
            for file in set.file where file.package == "wiki.api.v1" {
                Self.collect(messages: file.messageType, parent: file.package, into: &messages)
                Self.collect(enums: file.enumType, parent: file.package, into: &enums)
                for service in file.service {
                    services.append(service)
                    methods.append(contentsOf: service.method)
                }
            }
            self.messages = messages
            self.enums = enums
            self.services = services
            self.methods = methods
        }

        private static func collect(
            messages: [Google_Protobuf_DescriptorProto],
            parent: String,
            into result: inout [String: Google_Protobuf_DescriptorProto]
        ) {
            for message in messages {
                let fullName = parent + "." + message.name
                result[fullName] = message
                collect(messages: message.nestedType, parent: fullName, into: &result)
            }
        }

        private static func collect(
            enums: [Google_Protobuf_EnumDescriptorProto],
            parent: String,
            into result: inout [String: Google_Protobuf_EnumDescriptorProto]
        ) {
            for enumeration in enums {
                result[parent + "." + enumeration.name] = enumeration
            }
        }
    }

    // MARK: - Service contract

    private static let contractOperations: [(
        method: String, input: String, output: String, serverStreaming: Bool
    )] = [
        ("GetCapabilities", "GetCapabilitiesRequest", "GetCapabilitiesReply", false),
        ("ListWikis", "ListWikisRequest", "ListWikisReply", false),
        ("BeginUpload", "BeginUploadRequest", "BeginUploadReply", false),
        ("WriteUpload", "WriteUploadRequest", "WriteUploadReply", false),
        ("FinishUpload", "FinishUploadRequest", "FinishUploadReply", false),
        ("SubmitJob", "SubmitJobRequest", "SubmitJobReply", false),
        ("FindSubmission", "FindSubmissionRequest", "FindSubmissionReply", false),
        ("ListJobs", "ListJobsRequest", "ListJobsReply", false),
        ("GetJob", "GetJobRequest", "GetJobReply", false),
        ("CancelJob", "CancelJobRequest", "CancelJobReply", false),
        ("RetryJob", "RetryJobRequest", "RetryJobReply", false),
        ("ListJobChanges", "ListJobChangesRequest", "ListJobChangesReply", false),
        ("ListJobConflicts", "ListJobConflictsRequest", "ListJobConflictsReply", false),
        ("ResolveJobConflict", "ResolveJobConflictRequest", "ResolveJobConflictReply", false),
        ("WatchJobs", "WatchJobsRequest", "JobEvent", true),
        ("GetSource", "GetSourceRequest", "GetSourceReply", false),
        ("GetPage", "GetPageRequest", "GetPageReply", false),
        ("ListPages", "ListPagesRequest", "ListPagesReply", false),
        ("ReadContent", "ReadContentRequest", "ReadContentReply", false),
    ]

    private static func checkService(_ index: SchemaIndex) throws {
        guard index.services.count == 1 else {
            throw ContractViolation(reason: "expected exactly one service in wiki.api.v1, found \(index.services.count)")
        }
        let service = index.services[0]
        guard service.name == "WikiApi" else {
            throw ContractViolation(reason: "service is \(service.name), expected WikiApi")
        }
        let actualNames = service.method.map(\.name)
        let expectedNames = contractOperations.map(\.method)
        guard actualNames.count == expectedNames.count,
              Set(actualNames) == Set(expectedNames) else {
            throw ContractViolation(reason: """
                service methods do not match the contract.
                expected: \(expectedNames.joined(separator: ", "))
                actual: \(actualNames.joined(separator: ", "))
                """)
        }
        for expected in contractOperations {
            guard let method = service.method.first(where: { $0.name == expected.method }) else {
                throw ContractViolation(reason: "missing method \(expected.method)")
            }
            let expectedInput = ".wiki.api.v1." + expected.input
            let expectedOutput = ".wiki.api.v1." + expected.output
            guard method.inputType == expectedInput else {
                throw ContractViolation(reason: "\(expected.method) input is \(method.inputType), expected \(expectedInput)")
            }
            guard method.outputType == expectedOutput else {
                throw ContractViolation(reason: "\(expected.method) output is \(method.outputType), expected \(expectedOutput)")
            }
            if method.clientStreaming {
                throw ContractViolation(reason: "\(expected.method) must not use client streaming")
            }
            let streaming = method.serverStreaming
            guard streaming == expected.serverStreaming else {
                throw ContractViolation(reason: "\(expected.method) serverStreaming is \(streaming), expected \(expected.serverStreaming)")
            }
        }
    }

    private static func leafName(of fullyQualifiedName: String) -> String {
        fullyQualifiedName.split(separator: ".").last.map(String.init) ?? fullyQualifiedName
    }

    // MARK: - Enum contract

    private static let contractEnums: [(name: String, values: [(name: String, number: Int32)])] = [
        ("wiki.api.v1.IntentKind", [
            ("INTENT_KIND_UNSPECIFIED", 0),
            ("INTENT_KIND_CONVERT", 1),
            ("INTENT_KIND_INGEST", 2),
        ]),
        // Additive (D8): the queue execution options' intents.
        ("wiki.api.v1.TranscriptionIntent", [
            ("TRANSCRIPTION_INTENT_UNSPECIFIED", 0),
            ("TRANSCRIPTION_INTENT_CAPTIONS", 1),
            ("TRANSCRIPTION_INTENT_ON_DEVICE_SPEECH", 2),
        ]),
        ("wiki.api.v1.WorkloadIntent", [
            ("WORKLOAD_INTENT_UNSPECIFIED", 0),
            ("WORKLOAD_INTENT_IMPORT_CONVERSION", 1),
            ("WORKLOAD_INTENT_REFRESH_SOURCE", 2),
        ]),
        ("wiki.api.v1.ConflictTextRole", [
            ("CONFLICT_TEXT_ROLE_UNSPECIFIED", 0),
            ("CONFLICT_TEXT_ROLE_BASE", 1),
            ("CONFLICT_TEXT_ROLE_CURRENT", 2),
            ("CONFLICT_TEXT_ROLE_PROPOSED", 3),
        ]),
        ("wiki.api.v1.JobState", [
            ("JOB_STATE_UNSPECIFIED", 0),
            ("JOB_STATE_QUEUED", 1),
            ("JOB_STATE_RUNNING", 2),
            ("JOB_STATE_CANCELLING", 3),
            ("JOB_STATE_AWAITING_INPUT", 4),
            ("JOB_STATE_NEEDS_REVIEW", 5),
            ("JOB_STATE_SUCCEEDED", 6),
            ("JOB_STATE_FAILED", 7),
            ("JOB_STATE_CANCELLED", 8),
        ]),
        ("wiki.api.v1.StageKind", [
            ("STAGE_KIND_UNSPECIFIED", 0),
            ("STAGE_KIND_CONVERSION", 1),
            ("STAGE_KIND_INGESTION", 2),
        ]),
        ("wiki.api.v1.StageState", [
            ("STAGE_STATE_UNSPECIFIED", 0),
            ("STAGE_STATE_PENDING", 1),
            ("STAGE_STATE_RUNNING", 2),
            ("STAGE_STATE_SUCCEEDED", 3),
            ("STAGE_STATE_FAILED", 4),
            ("STAGE_STATE_SKIPPED", 5),
            ("STAGE_STATE_CANCELLED", 6),
        ]),
        ("wiki.api.v1.JobAction", [
            ("JOB_ACTION_UNSPECIFIED", 0),
            ("JOB_ACTION_CANCEL", 1),
            ("JOB_ACTION_RETRY", 2),
            ("JOB_ACTION_RESOLVE_CONFLICT", 3),
        ]),
        ("wiki.api.v1.FailureReason", [
            ("FAILURE_REASON_UNSPECIFIED", 0),
            ("FAILURE_REASON_CONVERTER_FAILED", 1),
            ("FAILURE_REASON_INPUT_UNSUPPORTED", 2),
            ("FAILURE_REASON_INGESTION_FAILED", 3),
            ("FAILURE_REASON_PROVIDER_UNAVAILABLE", 4),
            ("FAILURE_REASON_INTERRUPTED", 5),
            ("FAILURE_REASON_INTERNAL", 6),
        ]),
        ("wiki.api.v1.Reason", [
            ("REASON_UNSPECIFIED", 0),
            ("REASON_INVALID_REQUEST", 1),
            ("REASON_UNAUTHENTICATED", 2),
            ("REASON_PERMISSION_DENIED", 3),
            ("REASON_WIKI_NOT_FOUND", 4),
            ("REASON_JOB_NOT_FOUND", 5),
            ("REASON_UPLOAD_NOT_FOUND", 6),
            ("REASON_SOURCE_NOT_FOUND", 7),
            ("REASON_PAGE_NOT_FOUND", 8),
            ("REASON_CONTENT_NOT_FOUND", 9),
            ("REASON_SUBMISSION_CONFLICT", 10),
            ("REASON_UPLOAD_OFFSET_MISMATCH", 11),
            ("REASON_UPLOAD_NOT_FINISHED", 12),
            ("REASON_UPLOAD_EXPIRED", 13),
            ("REASON_UPLOAD_SIZE_MISMATCH", 14),
            ("REASON_UPLOAD_DIGEST_MISMATCH", 15),
            ("REASON_CONFLICT_CHANGED", 16),
            ("REASON_ACTION_NOT_PERMITTED", 17),
            ("REASON_TOO_LARGE", 18),
            ("REASON_CAPABILITY_MISMATCH", 19),
            ("REASON_RESYNC_REQUIRED", 20),
            ("REASON_NOT_IMPLEMENTED", 21),
            ("REASON_UNAVAILABLE", 22),
            ("REASON_DEADLINE_EXCEEDED", 23),
        ]),
    ]

    private static func checkEnums(_ index: SchemaIndex) throws {
        for expected in contractEnums {
            guard let enumeration = index.enums[expected.name] else {
                throw ContractViolation(reason: "missing enum \(expected.name)")
            }
            let expectedByNumber = Dictionary(expected.values.map { ($0.number, $0.name) },
                                              uniquingKeysWith: { first, _ in first })
            let actualByNumber = Dictionary(enumeration.value.map { ($0.number, $0.name) },
                                            uniquingKeysWith: { first, _ in first })
            guard enumeration.value.count == expected.values.count,
                  actualByNumber == expectedByNumber else {
                throw ContractViolation(reason: """
                    enum \(expected.name) members do not match the contract.
                    expected: \(expected.values.map { "\($0.name)=\($0.number)" }.joined(separator: ", "))
                    actual: \(enumeration.value.map { "\($0.name)=\($0.number)" }.joined(separator: ", "))
                    """)
            }
        }
    }

    // MARK: - No caller identity in requests

    private static let forbiddenIdentityFieldNames = ["principal", "identity", "caller", "login", "user_id"]

    private static func checkNoCallerIdentity(_ index: SchemaIndex) throws {
        // Walk each method's actual inputType from the descriptor, so a
        // same-named request in another package or nesting scope cannot
        // evade the walk.
        for method in index.methods {
            var visited = Set<String>()
            try walk(index, messageNamed: method.inputType, request: method.name, visited: &visited)
        }
    }

    private static func walk(
        _ index: SchemaIndex,
        messageNamed fullyQualifiedName: String,
        request: String,
        visited: inout Set<String>
    ) throws {
        let fullName = fullyQualifiedName.hasPrefix(".")
            ? String(fullyQualifiedName.dropFirst()) : fullyQualifiedName
        guard !visited.contains(fullName) else { return }
        visited.insert(fullName)
        guard let message = index.messages[fullName] else {
            // google.protobuf.* wrappers carry no contract fields. A type
            // inside the contract package that the descriptor does not
            // resolve is a defect, not an excuse.
            if fullName.hasPrefix("wiki.api.v1.") {
                throw ContractViolation(reason: """
                    request \(request) references unresolved message \(fullName)
                    """)
            }
            return
        }
        for field in message.field {
            if forbiddenIdentityFieldNames.contains(field.name) {
                throw ContractViolation(reason: """
                    request \(request) carries an identity field '\(field.name)' \
                    in \(fullName); identity belongs at the transport boundary
                    """)
            }
            guard field.type == .message, field.hasTypeName, field.typeName.hasPrefix(".") else { continue }
            try walk(index, messageNamed: String(field.typeName.dropFirst()), request: request, visited: &visited)
        }
    }

    // MARK: - Message shapes

    private enum FieldType {
        case string, bytes, bool, uint32, uint64, int64
        case message(String)
        case enumeration(String)
    }

    private struct FieldSpec {
        let name: String
        let number: Int32
        let type: FieldType
        var repeated: Bool = false
        var optional: Bool = false
        var oneof: String? = nil
    }

    private static func field(
        _ name: String, _ number: Int32, _ type: FieldType,
        repeated: Bool = false, optional: Bool = false, oneof: String? = nil
    ) -> FieldSpec {
        FieldSpec(name: name, number: number, type: type,
                  repeated: repeated, optional: optional, oneof: oneof)
    }

    private static func api(_ name: String) -> FieldType {
        .message("wiki.api.v1." + name)
    }

    private static let timestampType: FieldType = .message("google.protobuf.Timestamp")
    private static let jobEventCursor: FieldType = .message("wiki.api.v1.JobEventCursor")

    private static let contractMessages: [(name: String, fields: [FieldSpec])] = [
        ("wiki.api.v1.ConflictTarget", [
            field("page", 1, api("PageId"), oneof: "target"),
            field("wiki_index", 2, api("WikiIndex"), oneof: "target"),
        ]),
        ("wiki.api.v1.ContentRef", [
            field("source_content", 1, api("SourceContent"), oneof: "reference"),
            field("source_markdown", 2, api("SourceMarkdown"), oneof: "reference"),
            field("page_version", 3, api("PageVersion"), oneof: "reference"),
            field("wiki_index_version", 4, api("WikiIndexVersion"), oneof: "reference"),
            field("conflict_text", 5, api("ConflictText"), oneof: "reference"),
        ]),
        ("wiki.api.v1.UploadInput", [
            field("upload_id", 1, api("UploadId")),
            field("sha256", 2, .bytes),
        ]),
        ("wiki.api.v1.MergedBody.UploadBody", [
            field("upload_id", 1, api("UploadId")),
            field("sha256", 2, .bytes),
        ]),
        ("wiki.api.v1.WriteUploadRequest", [
            field("wiki_id", 1, api("WikiId")),
            field("upload_id", 2, api("UploadId")),
            field("offset", 3, .uint64),
            field("data", 4, .bytes),
        ]),
        ("wiki.api.v1.SubmitJobRequest", [
            field("wiki_id", 1, api("WikiId")),
            field("submission_id", 2, api("SubmissionId")),
            field("inline", 3, api("InlineInput"), oneof: "input"),
            field("upload", 4, api("UploadInput"), oneof: "input"),
            field("source", 5, api("SourceInput"), oneof: "input"),
            field("convert", 6, api("ConvertIntent"), oneof: "intent"),
            field("ingest", 7, api("IngestIntent"), oneof: "intent"),
            // Additive (D8): the queue execution options the local app's
            // import surface sets. Absent means the server defaults.
            field("import_options", 8, api("ImportOptions"), optional: true),
        ]),
        ("wiki.api.v1.ImportOptions", [
            field("extra_sources", 1, api("SourceInput"), repeated: true),
            field("lint", 2, api("LintSelection"), optional: true),
            // Map fields: repeated synthesized <Name>Entry messages, pinned
            // below.
            field("stage_routing", 3,
                  .message("wiki.api.v1.ImportOptions.StageRoutingEntry"),
                  repeated: true),
            field("transcription_intent", 4,
                  .enumeration("wiki.api.v1.TranscriptionIntent"), optional: true),
            field("workload_intent", 5,
                  .enumeration("wiki.api.v1.WorkloadIntent"), optional: true),
            field("recorded_names", 6,
                  .message("wiki.api.v1.ImportOptions.RecordedNamesEntry"),
                  repeated: true),
        ]),
        ("wiki.api.v1.ImportOptions.StageRoutingEntry", [
            field("key", 1, .string),
            field("value", 2, .string),
        ]),
        ("wiki.api.v1.ImportOptions.RecordedNamesEntry", [
            field("key", 1, .string),
            field("value", 2, .string),
        ]),
        ("wiki.api.v1.LintSelection", [
            field("page_ids", 1, api("PageId"), repeated: true),
        ]),
        ("wiki.api.v1.ResolveJobConflictRequest", [
            field("wiki_id", 1, api("WikiId")),
            field("job_id", 2, api("JobId")),
            field("target", 3, api("ConflictTarget")),
            field("revision", 4, .bytes),
            field("keep_current", 5, api("KeepCurrent"), oneof: "resolution"),
            field("accept_proposed", 6, api("AcceptProposed"), oneof: "resolution"),
            field("merged_body", 7, api("MergedBody"), oneof: "resolution"),
        ]),
        ("wiki.api.v1.ListJobsReply", [
            field("jobs", 1, api("Job"), repeated: true),
            field("next_page_cursor", 2, .string, optional: true),
            field("snapshot_cursor", 3, jobEventCursor, optional: true),
        ]),
        ("wiki.api.v1.JobChange", [
            field("page", 1, api("PageId"), oneof: "target"),
            field("wiki_index", 2, api("WikiIndex"), oneof: "target"),
            field("page_version", 3, api("PageVersionId")),
            field("index_content", 4, api("ContentRef")),
        ]),
        ("wiki.api.v1.Job", [
            field("job_id", 1, api("JobId")),
            field("wiki_id", 2, api("WikiId")),
            field("submission_id", 3, api("SubmissionId")),
            field("accepted_at", 4, timestampType),
            field("finished_at", 5, timestampType, optional: true),
            field("revision", 6, .uint64),
            field("state", 7, .enumeration("wiki.api.v1.JobState")),
            field("input", 8, api("JobInput")),
            field("stages", 9, api("JobStage"), repeated: true),
            field("outputs", 10, api("JobOutputs")),
            field("awaiting_input", 11, api("AwaitingInput"), optional: true),
            field("review_required", 12, api("ReviewRequired"), optional: true),
            field("failure", 13, api("JobFailure"), optional: true),
            field("retry_of", 14, api("RetryInfo"), optional: true),
            field("permitted_actions", 15, .enumeration("wiki.api.v1.JobAction"), repeated: true),
        ]),
        ("wiki.api.v1.Wiki", [
            field("wiki_id", 1, api("WikiId")),
            field("display_name", 2, .string),
            field("created_at", 3, timestampType),
            field("last_used_at", 4, timestampType),
            field("home_page_id", 5, api("PageId"), optional: true),
        ]),
        ("wiki.api.v1.Page", [
            field("page_id", 1, api("PageId")),
            field("title", 2, .string),
            field("slug", 3, .string),
            field("version_id", 4, api("PageVersionId")),
            field("version_number", 5, .int64),
            field("created_at", 6, timestampType),
            field("updated_at", 7, timestampType),
            field("content", 8, api("ContentRef")),
            field("created_by", 9, .string, optional: true),
            field("last_edited_by", 10, .string, optional: true),
        ]),
        ("wiki.api.v1.ListPagesRequest", [
            field("wiki_id", 1, api("WikiId")),
            field("page_size", 2, .uint32),
            field("page_cursor", 3, .string, optional: true),
            field("sort_by", 4, .enumeration("wiki.api.v1.PageSortBy")),
        ]),
        ("wiki.api.v1.PageSummary", [
            field("page_id", 1, api("PageId")),
            field("title", 2, .string),
            field("slug", 3, .string),
            field("updated_at", 4, timestampType),
            field("created_at", 5, timestampType),
        ]),
    ]

    private static func checkMessageShapes(_ index: SchemaIndex) throws {
        for expected in contractMessages {
            try expectMessage(index, fullName: expected.name, fields: expected.fields)
        }
    }

    private static func expectMessage(
        _ index: SchemaIndex, fullName: String, fields: [FieldSpec]
    ) throws {
        guard let message = index.messages[fullName] else {
            throw ContractViolation(reason: "missing message \(fullName)")
        }
        let actualNames = Set(message.field.map(\.name))
        let expectedNames = Set(fields.map(\.name))
        guard actualNames == expectedNames else {
            throw ContractViolation(reason: """
                \(fullName) fields do not match the contract.
                expected: \(fields.map { "\($0.name)=\($0.number)" }.joined(separator: ", "))
                actual: \(message.field.map { "\($0.name)=\($0.number)" }.joined(separator: ", "))
                """)
        }
        for spec in fields {
            guard let actual = message.field.first(where: { $0.name == spec.name }) else {
                throw ContractViolation(reason: "\(fullName) is missing field \(spec.name)")
            }
            guard actual.number == spec.number else {
                throw ContractViolation(reason: "\(fullName).\(spec.name) number is \(actual.number), expected \(spec.number)")
            }
            let actualRepeated = actual.label == .repeated
            guard actualRepeated == spec.repeated else {
                throw ContractViolation(reason: "\(fullName).\(spec.name) repeated is \(actualRepeated), expected \(spec.repeated)")
            }
            guard actual.proto3Optional == spec.optional else {
                throw ContractViolation(reason: "\(fullName).\(spec.name) optional presence is \(actual.proto3Optional), expected \(spec.optional)")
            }
            try expectFieldType(actual, spec.type, on: fullName)
            let actualOneof = effectiveOneofName(of: actual, in: message)
            guard actualOneof == spec.oneof else {
                throw ContractViolation(reason: "\(fullName).\(spec.name) oneof is \(actualOneof ?? "none"), expected \(spec.oneof ?? "none")")
            }
        }
    }

    private static func expectFieldType(
        _ actual: Google_Protobuf_FieldDescriptorProto, _ expected: FieldType, on messageName: String
    ) throws {
        let where_ = messageName + " field " + actual.name
        switch expected {
        case .string:
            guard actual.type == .string, !actual.hasTypeName else {
                throw ContractViolation(reason: "\(where_) must be string, is \(actual.type) \(actual.typeName)")
            }
        case .bytes:
            guard actual.type == .bytes, !actual.hasTypeName else {
                throw ContractViolation(reason: "\(where_) must be bytes, is \(actual.type) \(actual.typeName)")
            }
        case .bool:
            guard actual.type == .bool else {
                throw ContractViolation(reason: "\(where_) must be bool, is \(actual.type)")
            }
        case .uint32:
            guard actual.type == .uint32 else {
                throw ContractViolation(reason: "\(where_) must be uint32, is \(actual.type)")
            }
        case .uint64:
            guard actual.type == .uint64 else {
                throw ContractViolation(reason: "\(where_) must be uint64, is \(actual.type)")
            }
        case .int64:
            guard actual.type == .int64 else {
                throw ContractViolation(reason: "\(where_) must be int64, is \(actual.type)")
            }
        case .message(let fullName):
            guard actual.type == .message, actual.typeName == "." + fullName else {
                throw ContractViolation(reason: "\(where_) must be message \(fullName), is \(actual.type) \(actual.typeName)")
            }
        case .enumeration(let fullName):
            guard actual.type == .`enum`, actual.typeName == "." + fullName else {
                throw ContractViolation(reason: "\(where_) must be enum \(fullName), is \(actual.type) \(actual.typeName)")
            }
        }
    }

    /// The oneof a field belongs to, ignoring proto3 synthetic oneofs
    /// (`optional` fields carry a synthetic oneof named after the field).
    private static func effectiveOneofName(
        of field: Google_Protobuf_FieldDescriptorProto,
        in message: Google_Protobuf_DescriptorProto
    ) -> String? {
        if field.proto3Optional { return nil }
        guard field.hasOneofIndex, message.oneofDecl.indices.contains(Int(field.oneofIndex)) else { return nil }
        return message.oneofDecl[Int(field.oneofIndex)].name
    }

    // MARK: - Targeted checks for the mutation test

    private enum TargetedCheck {
        case service, enums, noCallerIdentity, shapes
    }

    private static func run(_ check: TargetedCheck, on set: Google_Protobuf_FileDescriptorSet) throws {
        let index = SchemaIndex(set)
        switch check {
        case .service: try checkService(index)
        case .enums: try checkEnums(index)
        case .noCallerIdentity: try checkNoCallerIdentity(index)
        case .shapes: try checkMessageShapes(index)
        }
    }

    // MARK: - In-memory descriptor mutation helpers

    private static func mutateMessage(
        _ set: inout Google_Protobuf_FileDescriptorSet,
        fullName: String,
        _ body: (inout Google_Protobuf_DescriptorProto) -> Void
    ) throws {
        for index in set.file.indices {
            if mutateMessage(in: &set.file[index].messageType, parent: set.file[index].package,
                             fullName: fullName, body) {
                return
            }
        }
        throw ContractViolation(reason: "mutation target message not found: \(fullName)")
    }

    private static func mutateMessage(
        in messages: inout [Google_Protobuf_DescriptorProto],
        parent: String,
        fullName: String,
        _ body: (inout Google_Protobuf_DescriptorProto) -> Void
    ) -> Bool {
        for index in messages.indices {
            let current = parent.isEmpty ? messages[index].name : parent + "." + messages[index].name
            if current == fullName {
                body(&messages[index])
                return true
            }
            if mutateMessage(in: &messages[index].nestedType, parent: current,
                             fullName: fullName, body) {
                return true
            }
        }
        return false
    }

    private static func mutateEnum(
        _ set: inout Google_Protobuf_FileDescriptorSet,
        fullName: String,
        _ body: (inout Google_Protobuf_EnumDescriptorProto) -> Void
    ) throws {
        var applied = false
        for fileIndex in set.file.indices where set.file[fileIndex].package == "wiki.api.v1" {
            for enumIndex in set.file[fileIndex].enumType.indices
            where "wiki.api.v1." + set.file[fileIndex].enumType[enumIndex].name == fullName {
                body(&set.file[fileIndex].enumType[enumIndex])
                applied = true
            }
        }
        if !applied {
            throw ContractViolation(reason: "mutation target enum not found: \(fullName)")
        }
    }

    private static func mutateMethod(
        _ set: inout Google_Protobuf_FileDescriptorSet,
        methodName: String,
        _ body: (inout Google_Protobuf_MethodDescriptorProto) -> Void
    ) throws {
        var applied = false
        for fileIndex in set.file.indices {
            for serviceIndex in set.file[fileIndex].service.indices {
                for methodIndex in set.file[fileIndex].service[serviceIndex].method.indices
                where set.file[fileIndex].service[serviceIndex].method[methodIndex].name == methodName {
                    body(&set.file[fileIndex].service[serviceIndex].method[methodIndex])
                    applied = true
                }
            }
        }
        if !applied {
            throw ContractViolation(reason: "mutation target method not found: \(methodName)")
        }
    }

    private static func stringField(
        named name: String, number: Int32
    ) -> Google_Protobuf_FieldDescriptorProto {
        var field = Google_Protobuf_FieldDescriptorProto()
        field.name = name
        field.number = number
        field.label = .optional
        field.type = .string
        field.proto3Optional = true
        return field
    }

    // MARK: - Tests over the committed descriptor

    @Test func serviceMatchesContract() throws {
        let set = try Self.loadDescriptorSet()
        try Self.checkService(SchemaIndex(set))
    }

    @Test func enumsMatchContract() throws {
        let set = try Self.loadDescriptorSet()
        try Self.checkEnums(SchemaIndex(set))
    }

    @Test func requestsCarryNoCallerIdentity() throws {
        let set = try Self.loadDescriptorSet()
        try Self.checkNoCallerIdentity(SchemaIndex(set))
    }

    @Test func messageShapesMatchContract() throws {
        let set = try Self.loadDescriptorSet()
        try Self.checkMessageShapes(SchemaIndex(set))
    }

    /// Each mutation below must be caught by the targeted check it tries to
    /// defeat. This pins the checker itself, not just the schema: a checker
    /// that silently stopped comparing would otherwise pass every test
    /// above.
    @Test func contractCheckerRejectsMutations() throws {
        // A principal field on a message nested under a request must fail
        // the identity walk.
        try Self.expectMutationRejected(.noCallerIdentity) { set in
            try Self.mutateMessage(&set, fullName: "wiki.api.v1.MergedBody.UploadBody") { message in
                message.field.append(Self.stringField(named: "principal", number: 20))
            }
        }
        // Client streaming must fail the service check.
        try Self.expectMutationRejected(.service) { set in
            try Self.mutateMethod(&set, methodName: "GetJob") { method in
                method.clientStreaming = true
            }
        }
        // A renumbered enum value must fail the enum check.
        try Self.expectMutationRejected(.enums) { set in
            try Self.mutateEnum(&set, fullName: "wiki.api.v1.JobState") { enumeration in
                for index in enumeration.value.indices
                where enumeration.value[index].name == "JOB_STATE_FAILED" {
                    enumeration.value[index].number = 77
                }
            }
        }
        // An added method must fail the service check.
        try Self.expectMutationRejected(.service) { set in
            var method = Google_Protobuf_MethodDescriptorProto()
            method.name = "DeleteEverything"
            method.inputType = ".wiki.api.v1.GetJobRequest"
            method.outputType = ".wiki.api.v1.GetJobReply"
            try Self.mutateService(&set) { service in
                service.method.append(method)
            }
        }
        // A changed field type must fail the shape check.
        try Self.expectMutationRejected(.shapes) { set in
            try Self.mutateMessage(&set, fullName: "wiki.api.v1.JobChange") { message in
                for index in message.field.indices where message.field[index].name == "page_version" {
                    message.field[index].type = .string
                    message.field[index].typeName = ""
                }
            }
        }
        // A changed nested field number must fail the shape check.
        try Self.expectMutationRejected(.shapes) { set in
            try Self.mutateMessage(&set, fullName: "wiki.api.v1.MergedBody.UploadBody") { message in
                for index in message.field.indices where message.field[index].name == "sha256" {
                    message.field[index].number = 9
                }
            }
        }
        // A dropped optional must fail the shape check.
        try Self.expectMutationRejected(.shapes) { set in
            try Self.mutateMessage(&set, fullName: "wiki.api.v1.Job") { message in
                for index in message.field.indices where message.field[index].name == "finished_at" {
                    message.field[index].proto3Optional = false
                }
            }
        }
        // A renamed oneof arm must fail the shape check: the field keeps
        // its oneof membership but no longer carries the contracted name.
        try Self.expectMutationRejected(.shapes) { set in
            try Self.mutateMessage(&set, fullName: "wiki.api.v1.SubmitJobRequest") { message in
                for index in message.field.indices where message.field[index].name == "inline" {
                    message.field[index].name = "inlined"
                }
            }
        }
    }

    private static func mutateService(
        _ set: inout Google_Protobuf_FileDescriptorSet,
        _ body: (inout Google_Protobuf_ServiceDescriptorProto) -> Void
    ) throws {
        var applied = false
        for fileIndex in set.file.indices {
            for serviceIndex in set.file[fileIndex].service.indices {
                body(&set.file[fileIndex].service[serviceIndex])
                applied = true
            }
        }
        if !applied {
            throw ContractViolation(reason: "mutation target service not found")
        }
    }

    private static func expectMutationRejected(
        _ check: TargetedCheck,
        mutate: (inout Google_Protobuf_FileDescriptorSet) throws -> Void
    ) throws {
        var set = try loadDescriptorSet()
        try mutate(&set)
        #expect(throws: ContractViolation.self) {
            try run(check, on: set)
        }
    }

    // MARK: - Generated message round trips

    @Test func generatedMessagesRoundTrip() throws {
        try roundTrip(Self.awaitingInputJob())
        try roundTrip(Self.errorDetail(uploadOffset: 5))
        try roundTrip(Self.errorDetail(submissionConflict: "JOB-EXISTING"))
        try roundTrip(Self.errorDetail(notPermitted: [.resolveConflict, .cancel], state: .queued))
        try roundTrip(Self.contentRef { $0.sourceContent = Self.sourceContent() })
        try roundTrip(Self.contentRef { $0.sourceMarkdown = Self.sourceMarkdown() })
        try roundTrip(Self.contentRef { $0.pageVersion = Self.pageVersionRef() })
        try roundTrip(Self.contentRef { $0.wikiIndexVersion.version = 12 })
        try roundTrip(Self.contentRef { $0.conflictText = Self.conflictText() })
    }

    private func roundTrip<T: SwiftProtobuf.Message & Equatable>(_ message: T) throws {
        let bytes: [UInt8] = try message.serializedBytes()
        let decoded = try T(serializedBytes: bytes)
        #expect(decoded == message)
    }

    // ID wrapper builders: one per namespace, so a job id can never be
    // assigned where an upload id is expected — on the wire and in tests.
    private static func wikiId(_ value: String) -> WikiAPIWikiId {
        var id = WikiAPIWikiId(); id.value = value; return id
    }
    private static func jobId(_ value: String) -> WikiAPIJobId {
        var id = WikiAPIJobId(); id.value = value; return id
    }
    private static func submissionId(_ value: String) -> WikiAPISubmissionId {
        var id = WikiAPISubmissionId(); id.value = value; return id
    }
    private static func sourceId(_ value: String) -> WikiAPISourceId {
        var id = WikiAPISourceId(); id.value = value; return id
    }
    private static func pageId(_ value: String) -> WikiAPIPageId {
        var id = WikiAPIPageId(); id.value = value; return id
    }
    private static func pageVersionId(_ value: String) -> WikiAPIPageVersionId {
        var id = WikiAPIPageVersionId(); id.value = value; return id
    }
    private static func sourceContentVersionId(_ value: String) -> WikiAPISourceContentVersionId {
        var id = WikiAPISourceContentVersionId(); id.value = value; return id
    }
    private static func sourceMarkdownVersionId(_ value: String) -> WikiAPISourceMarkdownVersionId {
        var id = WikiAPISourceMarkdownVersionId(); id.value = value; return id
    }

    private static func timestamp() -> SwiftProtobuf.Google_Protobuf_Timestamp {
        var timestamp = SwiftProtobuf.Google_Protobuf_Timestamp()
        timestamp.seconds = 1_700_000_000
        timestamp.nanos = 250_000_000
        return timestamp
    }

    /// A job in AWAITING_INPUT carrying every structural field the plan's
    /// round-trip check names: stages, outputs, the conflict summary, and
    /// the optional singles (`retry_of`, and `review_required` stays unset
    /// because it does not apply in this state).
    private static func awaitingInputJob() -> WikiAPIJob {
        var job = WikiAPIJob()
        job.jobID = jobId("JOB-1")
        job.wikiID = wikiId("WIKI-1")
        job.submissionID = submissionId("SUB-1")
        job.acceptedAt = timestamp()
        job.revision = 7
        job.state = .awaitingInput

        var input = WikiAPIJobInput()
        input.displayName = "report.pdf"
        input.mediaType = "application/pdf"
        input.byteSize = 123_456
        input.sha256 = Data(repeating: 0xAB, count: 32)
        job.input = input

        var conversion = WikiAPIJobStage()
        conversion.kind = .conversion
        conversion.state = .succeeded
        conversion.startedAt = timestamp()
        conversion.finishedAt = timestamp()

        var stageFailure = WikiAPIStageFailure()
        stageFailure.reason = .ingestionFailed
        stageFailure.safeSummary = "ingestion stopped before publication"

        var ingestion = WikiAPIJobStage()
        ingestion.kind = .ingestion
        ingestion.state = .failed
        ingestion.startedAt = timestamp()
        ingestion.failure = stageFailure

        job.stages = [conversion, ingestion]

        var sourceRef = WikiAPISourceRef()
        sourceRef.sourceID = sourceId("SRC-1")
        sourceRef.contentVersion = sourceContentVersionId("SRCV-1")
        sourceRef.markdownVersion = sourceMarkdownVersionId("SRMD-1")

        var outputs = WikiAPIJobOutputs()
        outputs.source = sourceRef
        outputs.markdown = sourceRef
        job.outputs = outputs

        var summary = WikiAPIMergeConflictSummary()
        summary.unresolved = 2
        summary.resolved = 1
        var awaiting = WikiAPIAwaitingInput()
        awaiting.mergeConflict = summary
        job.awaitingInput = awaiting

        job.permittedActions = [.resolveConflict, .cancel]

        var retryInfo = WikiAPIRetryInfo()
        retryInfo.originalJobID = jobId("JOB-0")
        retryInfo.strategyChanged = true
        job.retryOf = retryInfo

        return job
    }

    private static func sourceContent() -> WikiAPISourceContent {
        var sourceContent = WikiAPISourceContent()
        sourceContent.sourceID = sourceId("SRC-1")
        sourceContent.versionID = sourceContentVersionId("SRCV-1")
        return sourceContent
    }

    private static func sourceMarkdown() -> WikiAPISourceMarkdown {
        var sourceMarkdown = WikiAPISourceMarkdown()
        sourceMarkdown.sourceID = sourceId("SRC-1")
        sourceMarkdown.versionID = sourceMarkdownVersionId("SRMD-1")
        return sourceMarkdown
    }

    private static func pageVersionRef() -> WikiAPIPageVersion {
        var pageVersion = WikiAPIPageVersion()
        pageVersion.pageID = pageId("PAGE-1")
        pageVersion.versionID = pageVersionId("PAGEV-1")
        return pageVersion
    }

    private static func conflictText() -> WikiAPIConflictText {
        var conflictText = WikiAPIConflictText()
        conflictText.jobID = jobId("JOB-1")
        var target = WikiAPIConflictTarget()
        target.page = pageId("PAGE-1")
        conflictText.target = target
        conflictText.role = .proposed
        conflictText.revision = Data([0x01, 0x02, 0x03])
        return conflictText
    }

    private static func contentRef(
        _ configure: (inout WikiAPIContentRef) -> Void
    ) -> WikiAPIContentRef {
        var reference = WikiAPIContentRef()
        configure(&reference)
        return reference
    }

    private static func errorDetail(uploadOffset: UInt64) -> WikiAPIErrorDetail {
        var detail = WikiAPIErrorDetail()
        detail.version = 1
        detail.reason = .uploadOffsetMismatch
        detail.message = "offset does not match the committed prefix"
        detail.retryable = false
        detail.serverInstanceID = "wiki-server-1"
        var context = WikiAPIUploadOffsetContext()
        context.committedOffset = uploadOffset
        detail.uploadOffset = context
        return detail
    }

    private static func errorDetail(submissionConflict existingJobId: String) -> WikiAPIErrorDetail {
        var detail = WikiAPIErrorDetail()
        detail.version = 1
        detail.reason = .submissionConflict
        detail.message = "submission id already used"
        detail.retryable = false
        detail.serverInstanceID = "wiki-server-1"
        var context = WikiAPISubmissionConflictContext()
        context.existingJobID = jobId(existingJobId)
        detail.submissionConflict = context
        return detail
    }

    private static func errorDetail(
        notPermitted actions: [WikiAPIJobAction], state: WikiAPIJobState
    ) -> WikiAPIErrorDetail {
        var detail = WikiAPIErrorDetail()
        detail.version = 1
        detail.reason = .actionNotPermitted
        detail.message = "action is not permitted in this state"
        detail.retryable = false
        detail.serverInstanceID = "wiki-server-1"
        var context = WikiAPINotPermittedContext()
        context.state = state
        context.permitted = actions
        detail.notPermitted = context
        return detail
    }

    // MARK: - Schema file conventions

    @Test func everySchemaFileDeclaresTheSharedSwiftPrefix() throws {
        let files = try FileManager.default.contentsOfDirectory(
            at: Self.protoDirectory(), includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "proto" }
        #expect(!files.isEmpty)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            #expect(
                text.contains(#"option swift_prefix = "WikiAPI";"#),
                "missing shared swift_prefix: \(file.lastPathComponent)"
            )
        }
    }

    // MARK: - Service stub target (plans/single-application-api.md Phase 2)

    static func serviceStubPath() -> URL {
        repoRoot().appendingPathComponent(
            "Protocol/wiki-api/generated/swift/wiki/api/v1/service.grpc.swift")
    }

    static func packageManifestPath() -> URL {
        repoRoot().appendingPathComponent("Package.swift")
    }

    /// The `rpc <Name>(` declarations in a schema — the source of truth for
    /// the operation surface (same grammar AppDaemonProtoCoverageTests pins
    /// for the app–daemon contract).
    static func schemaRPCs(from source: String) -> [String] {
        source.matches(of: /rpc\s+([A-Za-z][A-Za-z0-9]*)\s*\(/)
            .compactMap { match in
                String(match.output.1)
            }
    }

    /// The wire method names in the generated stub: one `method: "<Name>"`
    /// string per `GRPCCore.MethodDescriptor` the plugin emits.
    static func stubDescriptorMethods(from source: String) -> [String] {
        source.matches(of: /method: "([A-Za-z][A-Za-z0-9]*)"/)
            .compactMap { match in
                String(match.output.1)
            }
    }

    /// The text of the `.target(` declaration whose `name:` argument is
    /// `targetName`: from that declaration line through its closing `),`
    /// line at the targets-array indentation. (Balanced-brace matching does
    /// not work on this manifest — its arrays use square brackets.)
    static func manifestTargetBlock(
        named targetName: String, in manifest: String
    ) -> String? {
        let lines = manifest.split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        // `firstIndex` reaches the target's declaration before any deeper
        // dependency reference of the same name (WikiFSTests lists both).
        guard let nameLine = lines.firstIndex(where: {
            $0.contains("name: \"\(targetName)\"")
        }) else {
            return nil
        }
        guard let start = lines[..<nameLine].lastIndex(where: {
            $0.hasPrefix("        .target(")
        }) else {
            return nil
        }
        guard let end = lines[(nameLine + 1)...].firstIndex(where: {
            $0 == "        ),"
        }) else {
            return nil
        }
        return lines[start...end].joined(separator: "\n")
    }

    /// The generated WikiApi client declares exactly the operations of
    /// service.proto: the number of `rpc` declarations equals the number of
    /// generated method descriptors, the names match, and every operation
    /// has a lowerCamel client method. The compile-time descriptor reads at
    /// the end prove the WikiAPIGRPC target compiles and links.
    @Test func serviceStubDeclaresExactlyTheSchemaOperations() throws {
        let schema = try String(
            contentsOf: Self.repoRoot().appendingPathComponent(
                "Protocol/wiki-api/proto/wiki/api/v1/service.proto"),
            encoding: .utf8)
        let stub = try String(contentsOf: Self.serviceStubPath(), encoding: .utf8)

        let rpcs = Self.schemaRPCs(from: schema)
        #expect(!rpcs.isEmpty)
        let descriptors = Self.stubDescriptorMethods(from: stub)
        #expect(
            descriptors.count == rpcs.count,
            "generated method descriptors (\(descriptors.count)) must equal the rpc declarations in service.proto (\(rpcs.count))")
        #expect(
            Set(descriptors) == Set(rpcs),
            "generated operations drifted from service.proto: \(Set(descriptors).symmetricDifference(Set(rpcs)).sorted())")

        // The typed client surface: one lowerCamel method per rpc (the same
        // convention AppDaemonProtoCoverageTests pins for the daemon's
        // provider handlers).
        for rpc in rpcs {
            let handler = rpc.prefix(1).lowercased() + rpc.dropFirst()
            #expect(
                stub.contains("func \(handler)("),
                "generated client has no method \(handler) for rpc \(rpc)")
        }

        #expect(WikiAPIWikiApi.Method.GetCapabilities.descriptor.method == "GetCapabilities")
        #expect(WikiAPIWikiApi.Method.WatchJobs.descriptor.type == .serverStreaming)
    }

    /// The wiki-api generated tree holds exactly one `.grpc.swift` file —
    /// the WikiApi stub — so WikiAPIGRPC has no other source to claim and
    /// no "no services" stubs leak into WikiAPIContract's tree.
    @Test func generatedStubTreeHoldsExactlyOneServiceFile() throws {
        let generated = Self.repoRoot().appendingPathComponent("Protocol/wiki-api/generated/swift")
        let enumerator = FileManager.default.enumerator(
            at: generated, includingPropertiesForKeys: nil)
        var stubs: [String] = []
        while let next = enumerator?.nextObject() as? URL {
            if next.lastPathComponent.hasSuffix(".grpc.swift") {
                stubs.append(next.lastPathComponent)
            }
        }
        #expect(
            stubs.sorted() == ["service.grpc.swift"],
            "the wiki-api generated tree must hold exactly the WikiApi service stub, found \(stubs.sorted())")
    }

    /// Package.swift source contract for the Phase 2 split: WikiAPIContract
    /// stays messages-only — it names no gRPC product and does not depend
    /// on the stub target — while WikiAPIGRPC owns the gRPC products, the
    /// WikiAPIContract dependency, and the single generated stub source.
    @Test func wikiAPIContractTargetHasNoGRPCDependency() throws {
        let manifest = try String(contentsOf: Self.packageManifestPath(), encoding: .utf8)
        let contract = try #require(
            Self.manifestTargetBlock(named: "WikiAPIContract", in: manifest),
            "Package.swift has no WikiAPIContract target")
        let stub = try #require(
            Self.manifestTargetBlock(named: "WikiAPIGRPC", in: manifest),
            "Package.swift has no WikiAPIGRPC target")

        for forbidden in ["GRPCCore", "GRPCProtobuf", "grpc-swift-2",
                          "grpc-swift-protobuf", "grpc-swift-nio-transport", "WikiAPIGRPC"] {
            #expect(
                !contract.contains(forbidden),
                "WikiAPIContract must not depend on \(forbidden)")
        }
        #expect(
            contract.contains(#".product(name: "SwiftProtobuf", package: "swift-protobuf")"#),
            "WikiAPIContract depends on SwiftProtobuf")

        for required in ["\"WikiAPIContract\"",
                         #".product(name: "GRPCCore", package: "grpc-swift-2")"#,
                         #".product(name: "GRPCProtobuf", package: "grpc-swift-protobuf")"#] {
            #expect(stub.contains(required), "WikiAPIGRPC must depend on \(required)")
        }
        #expect(
            stub.contains(#"sources: ["wiki/api/v1/service.grpc.swift"]"#),
            "WikiAPIGRPC's only source is the generated service stub")
    }

    // MARK: - Contract document coverage

    @Test func contractDocumentCoversEveryOperation() throws {
        let set = try Self.loadDescriptorSet()
        let index = SchemaIndex(set)
        try #require(index.services.count == 1)
        let document = try String(contentsOf: Self.contractDocumentPath(), encoding: .utf8)
        let lines = document.split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        for method in index.methods {
            let input = Self.leafName(of: method.inputType)
            let output = Self.leafName(of: method.outputType)
            let requiresStream = method.serverStreaming
            let covered = lines.contains {
                Self.line($0, coversMethod: method.name, input: input, output: output,
                          requiresStream: requiresStream)
            }
            #expect(covered, """
                plans/application-protocol-v1.md has no heading or table row \
                for \(method.name) naming \(input) and \(output)
                """)
        }
    }

    private static func line(
        _ raw: String, coversMethod name: String, input: String, output: String,
        requiresStream: Bool
    ) -> Bool {
        // Only a heading or a table row can declare an operation; a passing
        // mention inside prose or another entry does not count.
        var line = raw.trimmingCharacters(in: .whitespaces)
        guard line.hasPrefix("#") || line.hasPrefix("|") else { return false }
        if line.hasPrefix("#") {
            while line.hasPrefix("#") { line.removeFirst() }
            line = line.trimmingCharacters(in: .whitespaces)
        } else if line.hasPrefix("|") {
            line.removeFirst()
            line = line.trimmingCharacters(in: .whitespaces)
        }
        guard line.hasPrefix(name),
              line.contains(input),
              line.contains(output) else { return false }
        if requiresStream && !line.contains("stream") { return false }
        return true
    }

    /// Every scenario row of the approved plan appears in the contract
    /// document, matched by its scenario text. The list here is copied from
    /// the plan's conformance-scenarios table, row by row.
    @Test func contractDocumentListsEveryScenario() throws {
        let document = try String(contentsOf: Self.contractDocumentPath(), encoding: .utf8)
        let lines = document.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        for scenario in Self.contractScenarios {
            // The scenario must be a table row whose FIRST cell is the
            // scenario text; a mention elsewhere does not count.
            let listed = lines.contains { line in
                guard line.hasPrefix("| ") else { return false }
                return line.dropFirst(2).hasPrefix(scenario)
            }
            #expect(
                listed,
                "plans/application-protocol-v1.md has no scenario table row for: \(scenario)"
            )
        }
    }

    static let contractScenarios: [String] = [
        "Drop the last chunk reply",
        "Replay a chunk whose bytes differ from the stored bytes",
        "Drop the acceptance reply, let the upload expire, resend the identical submission",
        "Convert only",
        "Disconnect the phone, restart the server after conversion",
        "Fail ingestion after conversion",
        "Repeat a submission with a renamed copy, inline instead of uploaded",
        "Cancel or restart during publication of five pages",
        "A user edits a different paragraph than the agent",
        "A user and the agent edit the same line",
        "Resolve every conflict",
        "Resolve with a stale `revision`, or read a conflict text with one",
        "Keep the user's edit on one page and accept the agent's edit on another",
        "Cancel in `AWAITING_INPUT`",
        "Replay a resolution after the job has republished",
        "Cancel in `NEEDS_REVIEW`",
        "Revoke access",
        "Close the Mac, reboot the server, submit from a phone, read from a browser",
        "Replay a submission after its upload expired, with the same digest",
        "Resend the same upload under a new submission ID, before it expires",
        "Resend an expired upload under a new submission ID, and under the original ID",
        "Replay a resolution with a different choice under the same revision",
        "Begin an upload again with the same request ID after it expired",
        "List three pages of jobs while one job changes between pages",
        "Read an index version after a later publication",
        "Decode an error on gRPC and on gRPC-Web",
        "Restart while a republish is enqueued, and while publication runs, with no cancel requested",
        "Restart after cancellation won but before its bookkeeping completes",
        "Restart after a queued job was cancelled, and after a cancel during a running stage before publication",
        "Restart after the conflict state is stored",
        "Restart after conversion is committed and before ingestion starts, with the stage still marked `RUNNING`",
        "Publication committed while ingestion is still marked `RUNNING`, then a restart",
        "A running job's publication is proven not committed at restart, with no cancel",
        "A cancel is recorded on a running job, then a restart",
        "Restart after a convert-only job's conversion is committed, before the job is marked `SUCCEEDED`, with the stage still marked `RUNNING`",
        "Restart during ingestion before publication, with a proven checkpoint",
        "Restart during ingestion before publication, without a proven checkpoint",
        "Replay a retry after the original job became ineligible",
        "Replay a resolution with an uploaded body after the upload was consumed",
        "Change a job between the snapshot cursor and the first page",
        "List jobs on a server without `job_watch`",
        "A job changes state between two pages, and between two polls",
        "Consume a streamed job hint and the final status in a browser",
        "Unary error in binary and in text gRPC-Web",
        "A stream delivers one message, then fails",
        "A unary call fails before any message",
        "Restart after a resolution is committed and before the republish",
        "Replay a resolution with an old token after its target conflicted again",
        "The same target conflicts again with identical base, current, and proposed text",
        "Keep the current text on a page deleted on main, and on the index",
        "A list whose next row would exceed the message bound",
        "An edit on main lands between the review and the commit",
        "Two different resolutions for the same target and token commit together",
        "Two resolutions for different targets in one job use one sealed upload, and both tokens stay current",
        "An upload expires between staging and commit, with the job and token still valid",
    ]

    @Test func planIndexLinksToTheContract() throws {
        let planIndex = try String(
            contentsOf: Self.repoRoot().appendingPathComponent("PLAN.md"), encoding: .utf8)
        // A real Markdown link to the contract, not a bare path mention.
        #expect(planIndex.contains("](plans/application-protocol-v1.md)"))
        #expect(FileManager.default.fileExists(atPath: Self.contractDocumentPath().path))
    }

    // MARK: - CI wiring

    @Test func ciWorkflowRunsTheSchemaGate() throws {
        let workflow = try String(
            contentsOf: Self.repoRoot().appendingPathComponent(".github/workflows/ci.yml"),
            encoding: .utf8)
        try Self.assertSchemaGateIsWired(workflow)

        // The gate check must fail on each of four altered copies.
        let gateCommented = try Self.withGateStepCommentedOut(workflow)
        #expect(throws: ContractViolation.self) { try Self.assertSchemaGateIsWired(gateCommented) }
        let gateMoved = try Self.withGateStepMovedToAnotherJob(workflow)
        #expect(throws: ContractViolation.self) { try Self.assertSchemaGateIsWired(gateMoved) }
        let filterReplaced = try Self.withMainTestFilterReplaced(workflow)
        #expect(throws: ContractViolation.self) { try Self.assertSchemaGateIsWired(filterReplaced) }
        let skipPatternAdded = try Self.withSkipPatternMatchingTheSuite(workflow)
        #expect(throws: ContractViolation.self) { try Self.assertSchemaGateIsWired(skipPatternAdded) }
    }

    private static func assertSchemaGateIsWired(_ workflow: String) throws {
        let jobBody = try swiftJobBody(in: workflow)
        let steps = Self.steps(in: jobBody)

        // An enabled step whose command actually runs the gate (not merely
        // mentions it).
        let gateSteps = steps.filter { step in
            step.contains { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard trimmed.hasPrefix("run:") else { return false }
                let command = trimmed.dropFirst("run:".count)
                    .trimmingCharacters(in: .whitespaces)
                return command.hasPrefix("make check-wiki-api-proto")
            }
        }
        guard gateSteps.count == 1 else {
            throw ContractViolation(reason: """
                expected exactly one enabled check-wiki-api-proto step in the swift job, \
                found \(gateSteps.count)
                """)
        }
        let gateStep = gateSteps[0]
        if gateStep.contains(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("if:") }) {
            throw ContractViolation(reason: "the schema-gate step must not carry an if: condition")
        }
        if gateStep.contains(where: {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("continue-on-error:")
        }) {
            throw ContractViolation(reason: "the schema-gate step must not carry continue-on-error")
        }

        // The main test step filters on WikiFSCoreTests as the actual
        // filter argument.
        let filterPattern = try NSRegularExpression(pattern: #"--filter '?WikiFSCoreTests'?"#)
        let mainStep = steps.first { step in
            step.contains { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard trimmed.hasPrefix("run:") else { return false }
                let range = NSRange(trimmed.startIndex..., in: trimmed)
                return filterPattern.firstMatch(in: trimmed, range: range) != nil
            }
        }
        guard let mainStep else {
            throw ContractViolation(reason: "no main test step filters on WikiFSCoreTests in the swift job")
        }

        // No SKIP pattern matches the contract suite as a regular expression.
        let skipLine = mainStep.first {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("SKIP:")
        }
        guard let skipLine else {
            throw ContractViolation(reason: "the main test step has no SKIP list")
        }
        let skipValue = try skipListValue(from: skipLine)
        for pattern in skipValue.split(separator: "|", omittingEmptySubsequences: false) {
            let patternText = String(pattern)
            guard !patternText.isEmpty else { continue }
            let regex = try NSRegularExpression(pattern: patternText)
            let range = NSRange("WikiAPIContractTests".startIndex..., in: "WikiAPIContractTests")
            if regex.firstMatch(in: "WikiAPIContractTests", range: range) != nil {
                throw ContractViolation(reason: "SKIP pattern '\(patternText)' matches WikiAPIContractTests")
            }
        }
    }

    /// The body of the required `swift` job, from its header to the next
    /// job, with YAML comment lines removed.
    private static func swiftJobBody(in workflow: String) throws -> Substring {
        let lines = uncommentedLines(of: workflow)
        guard let header = lines.firstIndex(where: { $0 == "  swift:" }) else {
            throw ContractViolation(reason: "ci.yml has no required swift job")
        }
        var end = lines.endIndex
        for index in lines.indices where index > header {
            if isJobHeader(lines[index]) { end = index; break }
        }
        return lines[header..<end].joined(separator: "\n")[...]
    }

    private static func isJobHeader(_ line: String) -> Bool {
        guard line.hasPrefix("  "), !line.hasPrefix("   ") else { return false }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasSuffix(":") else { return false }
        let key = trimmed.dropLast()
        return !key.isEmpty && !key.contains(" ") && key.first != "-"
    }

    /// Step blocks inside a job body: every line from one `      - ` step
    /// start to the next.
    private static func steps(in body: Substring) -> [[String]] {
        let lines = body.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var steps: [[String]] = []
        var current: [String]?
        for line in lines {
            if line.hasPrefix("      - ") || line == "      -" {
                if let existing = current { steps.append(existing) }
                current = [line]
            } else if current != nil {
                current?.append(line)
            }
        }
        if let existing = current { steps.append(existing) }
        return steps
    }

    private static func uncommentedLines(of text: String) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }
    }

    private static func skipListValue(from line: String) throws -> String {
        guard let openQuote = line.firstIndex(of: "'") else {
            throw ContractViolation(reason: "SKIP list is not quoted: \(line)")
        }
        let afterQuote = line.index(after: openQuote)
        guard let closeQuote = line[afterQuote...].firstIndex(of: "'") else {
            throw ContractViolation(reason: "SKIP list has no closing quote: \(line)")
        }
        return String(line[afterQuote..<closeQuote])
    }

    // MARK: - CI workflow mutations

    private static func withGateStepCommentedOut(_ workflow: String) throws -> String {
        var lines = workflow.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let range = try gateStepLineRange(in: lines)
        for index in range {
            lines[index] = "#" + lines[index]
        }
        return lines.joined(separator: "\n")
    }

    private static func withGateStepMovedToAnotherJob(_ workflow: String) throws -> String {
        var lines = workflow.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let range = try gateStepLineRange(in: lines)
        let gateLines = Array(lines[range])
        lines.removeSubrange(range)
        // Append the gate lines INSIDE the body of the job that follows the
        // swift job — after that job's last line, before the following job
        // header — so the step is structurally inside another job's steps
        // and outside the swift job body.
        let uncommented = lines.enumerated().filter { !$0.element.trimmingCharacters(in: .whitespaces).hasPrefix("#") }
        guard let swiftHeader = uncommented.first(where: { $0.element == "  swift:" }) else {
            throw ContractViolation(reason: "ci.yml has no required swift job")
        }
        guard let nextJob = uncommented.first(where: { $0.offset > swiftHeader.offset && isJobHeader($0.element) }) else {
            throw ContractViolation(reason: "ci.yml has no job after swift to move the gate into")
        }
        let insertion = uncommented.first(where: { $0.offset > nextJob.offset && isJobHeader($0.element) })?.offset
            ?? lines.count
        lines.insert(contentsOf: gateLines, at: insertion)
        return lines.joined(separator: "\n")
    }

    private static func gateStepLineRange(in lines: [String]) throws -> Range<Int> {
        let stepStarts = lines.indices
            .filter { !lines[$0].trimmingCharacters(in: .whitespaces).hasPrefix("#") }
            .filter { lines[$0].hasPrefix("      - ") }
            .sorted()
        for (position, start) in stepStarts.enumerated() {
            let end = position + 1 < stepStarts.count ? stepStarts[position + 1] : lines.count
            let step = lines[start..<end]
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }
            if step.contains(where: { $0.contains("make check-wiki-api-proto") }) {
                return start..<end
            }
        }
        throw ContractViolation(reason: "no check-wiki-api-proto step found in ci.yml")
    }

    private static func withMainTestFilterReplaced(_ workflow: String) throws -> String {
        guard workflow.contains("--filter WikiFSCoreTests") else {
            throw ContractViolation(reason: "ci.yml main test filter not found")
        }
        return workflow.replacingOccurrences(
            of: "--filter WikiFSCoreTests", with: "--filter SomethingElseTests")
    }

    private static func withSkipPatternMatchingTheSuite(_ workflow: String) throws -> String {
        guard workflow.contains("WikiFSCoreTests --skip") || workflow.contains("--skip") else {
            throw ContractViolation(reason: "ci.yml main test skip list not found")
        }
        // Append a pattern that matches the contract suite.
        guard let skipRange = workflow.range(of: "SKIP: '[^']*'", options: .regularExpression) else {
            throw ContractViolation(reason: "ci.yml SKIP list not found")
        }
        var skipLine = workflow[skipRange]
        skipLine.insert(contentsOf: "|WikiAPI.*", at: skipLine.index(before: skipLine.endIndex))
        return workflow.replacingCharacters(in: skipRange, with: String(skipLine))
    }
}
#endif
