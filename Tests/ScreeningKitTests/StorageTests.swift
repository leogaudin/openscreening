import Foundation
import Testing
@testable import ScreeningKit

@Suite struct StorageTests {
    @Test func aBodyAlwaysHasASignedContentType() {
        // Without one the system adds its own, and Amazon S3 answers SignatureDoesNotMatch.
        let s = Storage(endpoint: URL(string: "https://s3.example.com")!, region: "auto", bucket: "films", accessKey: "a", secretKey: "b", publicBase: URL(string: "https://films.example.com")!)
        let r = s.sign("POST", "f.bin", query: ["uploadId": "1"], headers: [:], body: Data("x".utf8), date: .now)
        #expect(r.value(forHTTPHeaderField: "content-type") != nil)
        #expect(r.value(forHTTPHeaderField: "authorization")!.contains("SignedHeaders=content-type;"))
    }

    @Test func addressesAreEscapedOnce() {
        let s = Storage(endpoint: URL(string: "http://localhost:3900")!, region: "garage", bucket: "films", accessKey: "a", secretKey: "b", publicBase: URL(string: "https://x.test")!)
        let r = s.sign("PUT", "été.files/a b.bin", query: ["uploadId": "a+b/c="], headers: [:], body: Data(), date: Date(timeIntervalSince1970: 0))
        #expect(r.url!.absoluteString == "http://localhost:3900/films/%C3%A9t%C3%A9.files/a%20b.bin?uploadId=a%2Bb%2Fc%3D")
        #expect(r.value(forHTTPHeaderField: "x-amz-date") == "19700101T000000Z")
        #expect(r.value(forHTTPHeaderField: "authorization")!.contains("Credential=a/19700101/garage/s3/aws4_request, SignedHeaders=host;x-amz-content-sha256;x-amz-date,"))
    }

    @Test func errorsAreReadable() {
        #expect(Storage.tag("Code", in: Data("<Error><Code>NoSuchBucket</Code></Error>".utf8)) == "NoSuchBucket")
        #expect(Storage.Failure(status: 404, code: "NoSuchBucket").localizedDescription == "The bucket does not exist.")
    }

    @Test func gzipOpensWithTheSystemTool() throws {
        let text = Data(String(repeating: "screening ", count: 5000).utf8)
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString + ".gz")
        try Studio.gzip(text).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let tool = Process(), pipe = Pipe()
        tool.executableURL = URL(filePath: "/usr/bin/gunzip")
        tool.arguments = ["-c", file.path]
        tool.standardOutput = pipe
        try tool.run()
        let out = pipe.fileHandleForReading.readDataToEndOfFile()
        tool.waitUntilExit()
        #expect(tool.terminationStatus == 0 && out == text)
    }

    @Test func slugsAreReadableAndUnique() {
        let a = Studio.slug("L'Été à Málaga — Director’s Cut"), b = Studio.slug("L'Été à Málaga — Director’s Cut")
        #expect(a.hasPrefix("l-ete-a-malaga-director-s-") && a != b)
        #expect(Studio.slug("東京").allSatisfy { $0.isASCII })
        #expect(Studio.slug("").count == 12 && Studio.slug("!!!").count == 12)
    }

    @Test func srtBecomesWebVTT() throws {
        let vtt = try Captions.webVTT("\u{FEFF}1\r\n00:00:01,500 --> 00:00:02,000\r\nHello, you\r\n")
        #expect(vtt == "WEBVTT\n\n1\n00:00:01.500 --> 00:00:02.000\nHello, you\n")
        #expect(throws: CaptionsError.self) { try Captions.webVTT("just text") }
    }
}
