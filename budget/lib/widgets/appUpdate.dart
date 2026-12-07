import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:budget/functions.dart';
import 'package:budget/struct/settings.dart';
import 'package:budget/widgets/globalSnackbar.dart';
import 'package:budget/widgets/openPopup.dart';
import 'package:budget/widgets/openSnackbar.dart';
import 'package:budget/widgets/viewAllTransactionsButton.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

// Self-update for sideloaded Android builds of this fork.
//
// Builds are published as GitHub Releases of the fork. A release tag ends with
// the Android versionCode of the build (e.g. "build-26120723") and carries one
// .apk asset. The button compares that number with the installed build,
// downloads the APK and hands it to the system installer. Android itself
// refuses the update unless the APK is signed with the same key as the
// installed app.
//
// APP_UPDATE_FEED_URL can be overridden with --dart-define to test against a
// local server; release builds use the default.
const String appUpdateFeedUrl = String.fromEnvironment(
  "APP_UPDATE_FEED_URL",
  defaultValue:
      "https://api.github.com/repos/handsomevictor/Cashew/releases/latest",
);

const MethodChannel _appUpdateChannel =
    MethodChannel("com.budget.tracker_app/app_update");

bool get appUpdateSupported => !kIsWeb && Platform.isAndroid;

class AppRelease {
  AppRelease({
    required this.buildNumber,
    required this.tagName,
    required this.apkUrl,
    this.sizeBytes,
    this.notes,
  });

  final int buildNumber;
  final String tagName;
  final String apkUrl;
  final int? sizeBytes;
  final String? notes;

  // Returns null when the release cannot be used as an update
  // (no build number in the tag, or no APK attached).
  static AppRelease? fromGitHubJson(Map<String, dynamic> json) {
    final String tagName = (json["tag_name"] ?? "").toString();
    final RegExpMatch? buildMatch = RegExp(r"(\d+)$").firstMatch(tagName);
    if (buildMatch == null) return null;
    final int? buildNumber = int.tryParse(buildMatch.group(1)!);
    if (buildNumber == null) return null;

    for (final dynamic asset in (json["assets"] as List<dynamic>? ?? [])) {
      final String name = (asset["name"] ?? "").toString().toLowerCase();
      final String url = (asset["browser_download_url"] ?? "").toString();
      if (name.endsWith(".apk") && url.isNotEmpty) {
        return AppRelease(
          buildNumber: buildNumber,
          tagName: tagName,
          apkUrl: url,
          sizeBytes: asset["size"] is int ? asset["size"] as int : null,
          notes: json["body"]?.toString(),
        );
      }
    }
    return null;
  }
}

int getInstalledBuildNumber() {
  return int.tryParse(packageInfoGlobal?.buildNumber ?? "") ?? 0;
}

// Returns null when nothing usable has been published yet.
Future<AppRelease?> fetchLatestAppRelease() async {
  final http.Response response = await http.get(
    Uri.parse(appUpdateFeedUrl),
    headers: {"Accept": "application/vnd.github+json"},
  ).timeout(const Duration(seconds: 15));
  if (response.statusCode == 404) return null;
  if (response.statusCode != 200) {
    throw "Could not check for updates (HTTP ${response.statusCode})";
  }
  final AppRelease? release = AppRelease.fromGitHubJson(
      jsonDecode(utf8.decode(response.bodyBytes)) as Map<String, dynamic>);
  // The default feed is HTTPS; never follow it to a plain-HTTP download.
  if (release != null &&
      appUpdateFeedUrl.startsWith("https://") &&
      !release.apkUrl.startsWith("https://")) {
    throw "Update download link is not secure";
  }
  return release;
}

Future<File> downloadAppRelease(
  AppRelease release, {
  required void Function(double? progress) onProgress,
}) async {
  final Directory directory =
      Directory("${(await getTemporaryDirectory()).path}/app_update");
  if (await directory.exists()) await directory.delete(recursive: true);
  await directory.create(recursive: true);
  final File file = File("${directory.path}/update.apk");

  final http.Client client = http.Client();
  try {
    final http.StreamedResponse response = await client
        .send(http.Request("GET", Uri.parse(release.apkUrl)))
        .timeout(const Duration(seconds: 30));
    if (response.statusCode != 200) {
      throw "Download failed (HTTP ${response.statusCode})";
    }
    final int? total = response.contentLength ?? release.sizeBytes;
    int received = 0;
    int lastReportedPercent = -1;
    final IOSink sink = file.openWrite();
    try {
      await for (final List<int> chunk
          in response.stream.timeout(const Duration(seconds: 60))) {
        sink.add(chunk);
        received += chunk.length;
        if (total != null && total > 0) {
          final int percent = (received * 100 / total).floor();
          if (percent != lastReportedPercent) {
            lastReportedPercent = percent;
            onProgress(received / total);
          }
        }
      }
    } finally {
      await sink.close();
    }
    if (release.sizeBytes != null && received != release.sizeBytes) {
      throw "Download incomplete ($received of ${release.sizeBytes} bytes)";
    }
    return file;
  } finally {
    client.close();
  }
}

// Opens the system installer, which asks the user to confirm.
Future<void> installAppRelease(File apk) async {
  await _appUpdateChannel.invokeMethod("installApk", {"path": apk.path});
}

enum _AppUpdateStatus { idle, checking, downloading }

class CheckForUpdateButton extends StatefulWidget {
  const CheckForUpdateButton({super.key});

  @override
  State<CheckForUpdateButton> createState() => _CheckForUpdateButtonState();
}

class _CheckForUpdateButtonState extends State<CheckForUpdateButton> {
  _AppUpdateStatus status = _AppUpdateStatus.idle;
  double? downloadProgress;

  void _setStatus(_AppUpdateStatus newStatus, {double? progress}) {
    if (!mounted) return;
    setState(() {
      status = newStatus;
      downloadProgress = progress;
    });
  }

  String get _label {
    switch (status) {
      case _AppUpdateStatus.idle:
        return "Check for updates";
      case _AppUpdateStatus.checking:
        return "Checking for updates...";
      case _AppUpdateStatus.downloading:
        return downloadProgress == null
            ? "Downloading update..."
            : "Downloading update ${(downloadProgress! * 100).floor()}%";
    }
  }

  Future<void> _checkForUpdate() async {
    if (status != _AppUpdateStatus.idle) return;
    _setStatus(_AppUpdateStatus.checking);
    try {
      final AppRelease? release = await fetchLatestAppRelease();
      final int installed = getInstalledBuildNumber();
      if (!mounted) return;

      if (release == null) {
        openSnackbar(SnackbarMessage(
          title: "No update available",
          description: "No release has been published yet",
          icon: Icons.info_outline_rounded,
        ));
        return;
      }
      if (release.buildNumber <= installed) {
        openSnackbar(SnackbarMessage(
          title: "You're up to date",
          description: "Build $installed",
          icon: Icons.check_circle_outline_rounded,
        ));
        return;
      }

      final String size = release.sizeBytes == null
          ? ""
          : " (${(release.sizeBytes! / (1024 * 1024)).toStringAsFixed(0)} MB)";
      String notes = (release.notes ?? "").trim();
      if (notes.length > 400) notes = notes.substring(0, 400) + "...";
      final bool? confirmed = await openPopup<bool>(
        context,
        icon: Icons.system_update_rounded,
        title: "Update available",
        description: "Build $installed → ${release.buildNumber}$size" +
            (notes.isEmpty ? "" : "\n\n$notes"),
        onSubmitLabel: "Download",
        onSubmit: () => popRoute(context, true),
        onCancelLabel: "Not now",
        onCancel: () => popRoute(context, false),
      );
      if (confirmed != true) return;

      _setStatus(_AppUpdateStatus.downloading);
      final File apk = await downloadAppRelease(
        release,
        onProgress: (double? progress) =>
            _setStatus(_AppUpdateStatus.downloading, progress: progress),
      );
      await installAppRelease(apk);
    } catch (e) {
      print("App update failed: " + e.toString());
      openSnackbar(SnackbarMessage(
        title: "Update failed",
        description: e is TimeoutException
            ? "The connection timed out"
            : e is PlatformException
                ? (e.message ?? e.code)
                : e.toString(),
        icon: Icons.warning_rounded,
        timeout: const Duration(milliseconds: 6000),
      ));
    } finally {
      _setStatus(_AppUpdateStatus.idle);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!appUpdateSupported) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsetsDirectional.only(top: 8),
      child: LowKeyButton(
        onTap: _checkForUpdate,
        text: _label,
      ),
    );
  }
}
