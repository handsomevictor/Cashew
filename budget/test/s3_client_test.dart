// Tests for the fork's S3 client.
//
// The signature tests use the worked examples from the AWS documentation
// ("Signature Calculations for the Authorization Header", Amazon S3 API
// reference), including its published example credentials.
//
// The round-trip test only runs when S3_TEST_ENDPOINT, S3_TEST_BUCKET,
// S3_TEST_ACCESS_KEY and S3_TEST_SECRET_KEY are set, e.g. against a local
// S3-compatible server.
import 'dart:io';
import 'dart:typed_data';

import 'package:budget/struct/s3Client.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const String accessKey = "AKIAIOSFODNN7EXAMPLE";
  const String secretKey = "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY";
  const String host = "examplebucket.s3.amazonaws.com";
  const String amzDate = "20130524T000000Z";
  final String emptyHash = s3Sha256Hex(const []);

  String sign(String method, String uri, String query,
          Map<String, String> headers, String payloadHash) =>
      s3Authorization(
        method: method,
        canonicalUri: uri,
        canonicalQuery: query,
        headers: headers,
        payloadHash: payloadHash,
        accessKeyId: accessKey,
        secretAccessKey: secretKey,
        region: "us-east-1",
        amzDate: amzDate,
      );

  group("Signature Version 4, AWS documentation examples", () {
    test("GET object", () {
      expect(
        sign("GET", "/test.txt", "", {
          "Host": host,
          "Range": "bytes=0-9",
          "x-amz-content-sha256": emptyHash,
          "x-amz-date": amzDate,
        }, emptyHash),
        "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request, "
        "SignedHeaders=host;range;x-amz-content-sha256;x-amz-date, "
        "Signature=f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41",
      );
    });

    test("PUT object", () {
      String payloadHash = s3Sha256Hex("Welcome to Amazon S3.".codeUnits);
      expect(payloadHash,
          "44ce7dd67c959e0d3524ffac1771dfbba87d2b6b4b4e99e42034a8b803f8b072");
      expect(
        sign("PUT", "/" + s3UriEncode("test\$file.text"), "", {
          "Host": host,
          "Date": "Fri, 24 May 2013 00:00:00 GMT",
          "x-amz-content-sha256": payloadHash,
          "x-amz-date": amzDate,
          "x-amz-storage-class": "REDUCED_REDUNDANCY",
        }, payloadHash),
        endsWith(
            "Signature=98ad721746da40c64f1a55b78f14c238d841ea1380cd77a1b5971af0ece108bd"),
      );
    });

    test("GET bucket lifecycle (query key without value)", () {
      expect(
        sign("GET", "/", s3CanonicalQuery({"lifecycle": ""}), {
          "Host": host,
          "x-amz-content-sha256": emptyHash,
          "x-amz-date": amzDate,
        }, emptyHash),
        endsWith(
            "Signature=fea454ca298b7da1c68078a5d1bdbfbbe0d65c699e0f91ac7a200a0136783543"),
      );
    });

    test("List objects (query is sorted)", () {
      expect(
        sign("GET", "/", s3CanonicalQuery({"prefix": "J", "max-keys": "2"}), {
          "Host": host,
          "x-amz-content-sha256": emptyHash,
          "x-amz-date": amzDate,
        }, emptyHash),
        endsWith(
            "Signature=34b48302e7b5fa45bde8084f4b7868a86f0a534bc59db6670ed5711ef69dc6f7"),
      );
    });
  });

  group("encoding", () {
    test("only unreserved characters stay as they are", () {
      expect(s3UriEncode("a b/c~d_e-f.g+h=é"), "a%20b%2Fc~d_e-f.g%2Bh%3D%C3%A9");
      expect(s3UriEncode("dir/a b.sqlite", encodeSlash: false),
          "dir/a%20b.sqlite");
    });

    test("timestamp is UTC in the basic ISO 8601 form", () {
      expect(s3AmzDate(DateTime.utc(2026, 1, 2, 3, 4, 5)), "20260102T030405Z");
    });

    test("folder and endpoint are normalised", () {
      expect(S3Config.cleanPrefix(" /a//b/ "), "a/b");
      expect(S3Config.cleanPrefix(""), "");
      expect(S3Config.cleanEndpoint(" http://127.0.0.1:9000// "),
          "http://127.0.0.1:9000");
    });
  });

  Map<String, String> env = Platform.environment;
  String? endpoint = env["S3_TEST_ENDPOINT"];

  group("round trip against a real server", () {
    S3Config config({String? secret, String? bucket}) => S3Config(
          accessKeyId: env["S3_TEST_ACCESS_KEY"] ?? "",
          secretAccessKey: secret ?? env["S3_TEST_SECRET_KEY"] ?? "",
          bucket: bucket ?? env["S3_TEST_BUCKET"] ?? "",
          region: env["S3_TEST_REGION"] ?? "us-east-1",
          endpoint: endpoint ?? "",
        );
    String folder = "client test ${DateTime.now().microsecondsSinceEpoch}/";

    test("put, size, list with pagination, get", () async {
      S3Client client = S3Client(config());
      Uint8List first = Uint8List.fromList(List.generate(70000, (i) => i % 251));
      Uint8List second = Uint8List.fromList("second object".codeUnits);
      Uint8List third = Uint8List(0);
      await client.putObject(folder + "a first+object.bin", first);
      await client.putObject(folder + "b/second.bin", second);
      await client.putObject(folder + "c-empty.bin", third);

      expect(await client.objectSize(folder + "a first+object.bin"), 70000);
      expect(await client.objectSize(folder + "missing.bin"), isNull);

      // maxKeys 2 forces a second page.
      List<S3Object> listed =
          await client.listObjects(prefix: folder, maxKeys: 2);
      expect(listed.map((o) => o.key).toList(), [
        folder + "a first+object.bin",
        folder + "b/second.bin",
        folder + "c-empty.bin",
      ]);
      expect(listed.map((o) => o.size).toList(), [70000, 13, 0]);
      expect(
          listed.first.lastModified
              .isAfter(DateTime.now().subtract(Duration(minutes: 5))),
          isTrue);
      expect(
          (await client.listObjects(
                  prefix: folder, maxKeys: 2, firstPageOnly: true))
              .length,
          2);

      expect(await client.getObject(folder + "a first+object.bin"), first);
      expect(await client.getObject(folder + "b/second.bin"), second);
      expect(await client.getObject(folder + "c-empty.bin"), third);
      client.close();
    });

    test("a wrong secret key is rejected", () async {
      S3Client client = S3Client(config(secret: "not-the-secret"));
      await expectLater(
        client.listObjects(prefix: folder),
        throwsA(isA<S3Exception>()
            .having((e) => e.statusCode, "statusCode", 403)
            .having((e) => e.code, "code", "SignatureDoesNotMatch")),
      );
      client.close();
    });

    test("a missing object and a missing bucket report what is wrong",
        () async {
      S3Client client = S3Client(config());
      await expectLater(
        client.getObject(folder + "missing.bin"),
        throwsA(isA<S3Exception>().having((e) => e.code, "code", "NoSuchKey")),
      );
      client.close();
      S3Client other = S3Client(config(bucket: "no-such-bucket-here"));
      await expectLater(
        other.listObjects(),
        throwsA(
            isA<S3Exception>().having((e) => e.code, "code", "NoSuchBucket")),
      );
      other.close();
    });
  }, skip: endpoint == null ? "S3_TEST_ENDPOINT is not set" : false);
}
