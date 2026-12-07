// Minimal S3 client (fork addition): just the calls the backup feature needs,
// signed with AWS Signature Version 4. No bucket, key or address is built in;
// everything comes from the S3Config the user enters on the device.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:xml/xml.dart';

class S3Config {
  const S3Config({
    required this.accessKeyId,
    required this.secretAccessKey,
    required this.bucket,
    required this.region,
    this.prefix = "",
    this.endpoint = "",
  });

  final String accessKeyId;
  final String secretAccessKey;
  final String bucket;
  final String region;

  /// Folder inside the bucket. Stored without leading or trailing slashes.
  final String prefix;

  /// Empty for AWS. Set only for an S3-compatible service; the bucket is then
  /// addressed as `<endpoint>/<bucket>/...`.
  final String endpoint;

  /// "" or "folder/sub/": what object keys start with.
  String get keyPrefix => prefix.isEmpty ? "" : prefix + "/";

  static String cleanPrefix(String value) => value
      .trim()
      .split("/")
      .map((part) => part.trim())
      .where((part) => part.isNotEmpty)
      .join("/");

  static String cleanEndpoint(String value) {
    String endpoint = value.trim();
    while (endpoint.endsWith("/"))
      endpoint = endpoint.substring(0, endpoint.length - 1);
    return endpoint;
  }

  Map<String, dynamic> toJson() => {
        "accessKeyId": accessKeyId,
        "secretAccessKey": secretAccessKey,
        "bucket": bucket,
        "region": region,
        "prefix": prefix,
        "endpoint": endpoint,
      };

  static S3Config fromJson(Map<String, dynamic> json) => S3Config(
        accessKeyId: json["accessKeyId"] ?? "",
        secretAccessKey: json["secretAccessKey"] ?? "",
        bucket: json["bucket"] ?? "",
        region: json["region"] ?? "",
        prefix: cleanPrefix(json["prefix"] ?? ""),
        endpoint: cleanEndpoint(json["endpoint"] ?? ""),
      );
}

class S3Object {
  const S3Object({
    required this.key,
    required this.size,
    required this.lastModified,
  });
  final String key;
  final int size;
  final DateTime lastModified;

  String get name => key.split("/").last;
}

class S3Exception implements Exception {
  S3Exception(this.statusCode, this.code, this.message);
  final int statusCode;
  final String code;
  final String message;

  @override
  String toString() =>
      code + (message.isEmpty ? "" : ": " + message) + " (HTTP $statusCode)";
}

/// Percent-encodes the way Signature Version 4 requires: everything except
/// A-Z a-z 0-9 - _ . ~ is encoded, with uppercase hex.
String s3UriEncode(String value, {bool encodeSlash = true}) {
  const String unreserved =
      "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~";
  StringBuffer out = StringBuffer();
  for (int byte in utf8.encode(value)) {
    String char = String.fromCharCode(byte);
    if (unreserved.contains(char) || (char == "/" && !encodeSlash)) {
      out.write(char);
    } else {
      out.write("%" + byte.toRadixString(16).toUpperCase().padLeft(2, "0"));
    }
  }
  return out.toString();
}

/// Sorted, encoded query string. The same string goes into the URL and into
/// the signature, so the two cannot disagree.
String s3CanonicalQuery(Map<String, String> query) {
  List<String> keys = query.keys.toList()..sort();
  return keys
      .map((key) => s3UriEncode(key) + "=" + s3UriEncode(query[key]!))
      .join("&");
}

String s3Sha256Hex(List<int> bytes) => sha256.convert(bytes).toString();

String s3AmzDate(DateTime time) {
  DateTime utc = time.toUtc();
  String two(int n) => n.toString().padLeft(2, "0");
  return "${utc.year.toString().padLeft(4, "0")}${two(utc.month)}${two(utc.day)}"
      "T${two(utc.hour)}${two(utc.minute)}${two(utc.second)}Z";
}

/// Returns the Authorization header value for a request. [headers] must hold
/// every header to sign (including host and x-amz-date); [canonicalUri] and
/// [canonicalQuery] must already be encoded.
String s3Authorization({
  required String method,
  required String canonicalUri,
  required String canonicalQuery,
  required Map<String, String> headers,
  required String payloadHash,
  required String accessKeyId,
  required String secretAccessKey,
  required String region,
  required String amzDate,
  String service = "s3",
}) {
  Map<String, String> lowered = {
    for (MapEntry<String, String> header in headers.entries)
      header.key.toLowerCase():
          header.value.trim().replaceAll(RegExp(r"\s+"), " ")
  };
  List<String> names = lowered.keys.toList()..sort();
  String canonicalHeaders =
      names.map((name) => name + ":" + lowered[name]! + "\n").join();
  String signedHeaders = names.join(";");
  String canonicalRequest = [
    method,
    canonicalUri,
    canonicalQuery,
    canonicalHeaders,
    signedHeaders,
    payloadHash,
  ].join("\n");

  String date = amzDate.substring(0, 8);
  String scope = "$date/$region/$service/aws4_request";
  String stringToSign = [
    "AWS4-HMAC-SHA256",
    amzDate,
    scope,
    s3Sha256Hex(utf8.encode(canonicalRequest)),
  ].join("\n");

  List<int> hmac(List<int> key, String data) =>
      Hmac(sha256, key).convert(utf8.encode(data)).bytes;
  List<int> signingKey = hmac(
    hmac(hmac(hmac(utf8.encode("AWS4" + secretAccessKey), date), region),
        service),
    "aws4_request",
  );
  String signature =
      Hmac(sha256, signingKey).convert(utf8.encode(stringToSign)).toString();

  return "AWS4-HMAC-SHA256 Credential=$accessKeyId/$scope, "
      "SignedHeaders=$signedHeaders, Signature=$signature";
}

class S3Client {
  S3Client(this.config, {http.Client? httpClient, DateTime Function()? now})
      : _http = httpClient ?? http.Client(),
        _now = now ?? DateTime.now;

  final S3Config config;
  final http.Client _http;
  final DateTime Function() _now;

  static const Duration _shortTimeout = Duration(seconds: 30);
  static const Duration _transferTimeout = Duration(minutes: 3);

  void close() => _http.close();

  // AWS: https://<bucket>.s3.<region>.amazonaws.com/<key>. A bucket name with
  // dots does not match the TLS certificate that way, so it is addressed as
  // https://s3.<region>.amazonaws.com/<bucket>/<key>, as is any custom endpoint.
  ({String base, String pathStart}) _address() {
    if (config.endpoint.isNotEmpty) {
      return (base: config.endpoint, pathStart: "/" + config.bucket);
    }
    if (config.bucket.contains(".")) {
      return (
        base: "https://s3.${config.region}.amazonaws.com",
        pathStart: "/" + config.bucket
      );
    }
    return (
      base: "https://${config.bucket}.s3.${config.region}.amazonaws.com",
      pathStart: ""
    );
  }

  Future<http.Response> _send(
    String method, {
    String key = "",
    Map<String, String> query = const {},
    Uint8List? body,
    String? contentType,
    Duration timeout = _shortTimeout,
    Set<int> alsoAccept = const {},
  }) async {
    ({String base, String pathStart}) address = _address();
    String canonicalUri =
        address.pathStart + "/" + s3UriEncode(key, encodeSlash: false);
    String canonicalQuery = s3CanonicalQuery(query);
    Uri uri = Uri.parse(address.base +
        canonicalUri +
        (canonicalQuery.isEmpty ? "" : "?" + canonicalQuery));

    String payloadHash = s3Sha256Hex(body ?? const <int>[]);
    String amzDate = s3AmzDate(_now());
    Map<String, String> signed = {
      "host": uri.hasPort ? "${uri.host}:${uri.port}" : uri.host,
      "x-amz-content-sha256": payloadHash,
      "x-amz-date": amzDate,
    };
    String authorization = s3Authorization(
      method: method,
      canonicalUri: canonicalUri,
      canonicalQuery: canonicalQuery,
      headers: signed,
      payloadHash: payloadHash,
      accessKeyId: config.accessKeyId,
      secretAccessKey: config.secretAccessKey,
      region: config.region,
      amzDate: amzDate,
    );

    http.Request request = http.Request(method, uri)
      ..followRedirects = false
      ..headers["x-amz-content-sha256"] = payloadHash
      ..headers["x-amz-date"] = amzDate
      ..headers["Authorization"] = authorization;
    if (contentType != null) request.headers["Content-Type"] = contentType;
    if (body != null) request.bodyBytes = body;

    http.Response response =
        await http.Response.fromStream(await _http.send(request))
            .timeout(timeout);
    if ((response.statusCode >= 200 && response.statusCode < 300) ||
        alsoAccept.contains(response.statusCode)) return response;
    throw _error(response);
  }

  S3Exception _error(http.Response response) {
    String code = "";
    String message = "";
    try {
      XmlDocument document = XmlDocument.parse(utf8.decode(response.bodyBytes));
      code = document.findAllElements("Code").firstOrNull?.innerText ?? "";
      message =
          document.findAllElements("Message").firstOrNull?.innerText ?? "";
    } catch (e) {
      // HEAD responses and some proxies send no XML body.
    }
    if (code.isEmpty) {
      code = switch (response.statusCode) {
        301 => "PermanentRedirect",
        400 => "BadRequest",
        403 => "AccessDenied",
        404 => "NotFound",
        _ => "RequestFailed",
      };
    }
    // S3 names the bucket's real region when the configured one is wrong.
    String? actualRegion = response.headers["x-amz-bucket-region"];
    if (actualRegion != null &&
        actualRegion.isNotEmpty &&
        actualRegion != config.region) {
      message = "The bucket is in region $actualRegion, not ${config.region}." +
          (message.isEmpty ? "" : " " + message);
    }
    return S3Exception(response.statusCode, code, message);
  }

  Future<void> putObject(
    String key,
    Uint8List bytes, {
    String contentType = "application/octet-stream",
  }) async {
    await _send("PUT",
        key: key,
        body: bytes,
        contentType: contentType,
        timeout: _transferTimeout);
  }

  Future<Uint8List> getObject(String key) async {
    http.Response response =
        await _send("GET", key: key, timeout: _transferTimeout);
    return response.bodyBytes;
  }

  /// Size in bytes of the stored object, or null when it does not exist.
  Future<int?> objectSize(String key) async {
    http.Response response = await _send("HEAD", key: key, alsoAccept: {404});
    if (response.statusCode == 404) return null;
    return int.tryParse(response.headers["content-length"] ?? "");
  }

  /// Every object under [prefix], following pagination. [maxKeys] caps one
  /// page; pass [firstPageOnly] to check access without reading everything.
  Future<List<S3Object>> listObjects({
    String prefix = "",
    int maxKeys = 1000,
    bool firstPageOnly = false,
  }) async {
    List<S3Object> objects = [];
    String? continuationToken;
    do {
      http.Response response = await _send("GET", query: {
        "list-type": "2",
        "max-keys": maxKeys.toString(),
        if (prefix.isNotEmpty) "prefix": prefix,
        if (continuationToken != null) "continuation-token": continuationToken,
      });
      XmlDocument document = XmlDocument.parse(utf8.decode(response.bodyBytes));
      for (XmlElement item in document.findAllElements("Contents")) {
        String? key = item.getElement("Key")?.innerText;
        if (key == null) continue;
        objects.add(S3Object(
          key: key,
          size: int.tryParse(item.getElement("Size")?.innerText ?? "") ?? 0,
          lastModified:
              DateTime.tryParse(item.getElement("LastModified")?.innerText ?? "")
                      ?.toLocal() ??
                  DateTime.fromMillisecondsSinceEpoch(0),
        ));
      }
      bool truncated =
          document.findAllElements("IsTruncated").firstOrNull?.innerText ==
              "true";
      continuationToken = truncated
          ? document
              .findAllElements("NextContinuationToken")
              .firstOrNull
              ?.innerText
          : null;
    } while (continuationToken != null && firstPageOnly == false);
    return objects;
  }
}
