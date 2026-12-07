// Backup of the whole database to an S3 bucket the user owns (fork addition).
//
// Design, in short:
// - Every backup is a new object named after the time it was taken. Nothing in
//   the bucket is ever overwritten or deleted by the app, so a bad backup can
//   never replace a good one and the access key needs no delete permission.
// - The bucket details and access key are typed in on the device and kept in
//   the platform's secure storage. They are not part of the app settings, so
//   they never end up inside a backup file.
// - A backup counts as done only after the stored object's size was read back
//   and matches what was sent.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:budget/database/tables.dart';
import 'package:budget/struct/databaseGlobal.dart';
import 'package:budget/struct/s3Client.dart';
import 'package:budget/struct/settings.dart';
import 'package:budget/struct/syncClient.dart';
import 'package:budget/widgets/globalSnackbar.dart';
import 'package:budget/widgets/openSnackbar.dart';
import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

bool get s3BackupSupported => !kIsWeb;

/// How old the last good backup may get before the next one is made when the
/// app is opened or brought back to the front.
const Duration s3BackupInterval = Duration(hours: 20);

/// Do not retry a failed automatic backup more often than this.
const Duration s3BackupRetryInterval = Duration(minutes: 15);

/// Warn on screen once backups have been failing for this long.
const Duration s3BackupWarnAfter = Duration(days: 3);

const String s3BackupDefaultFolder = "cashew-backups";

class S3BackupException implements Exception {
  S3BackupException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// The database on this device is damaged, so it cannot be backed up.
class S3LocalDatabaseDamaged extends S3BackupException {
  S3LocalDatabaseDamaged(super.message);
}

// ---------------------------------------------------------------------------
// Bucket settings (secure storage)
// ---------------------------------------------------------------------------

const FlutterSecureStorage _secureStorage = FlutterSecureStorage();
const String _configStorageKey = "s3BackupConfig";

S3Config? _cachedConfig;
bool _configLoaded = false;

/// True once [loadS3Config] has found saved bucket settings.
bool get isS3BackupConfigured => _cachedConfig != null;

/// Bumped whenever settings or backup status change, so pages can refresh.
final ValueNotifier<int> s3BackupChanged = ValueNotifier<int>(0);

Future<S3Config?> loadS3Config() async {
  if (!s3BackupSupported) return null;
  if (_configLoaded) return _cachedConfig;
  try {
    String? stored = await _secureStorage.read(key: _configStorageKey);
    _cachedConfig =
        stored == null ? null : S3Config.fromJson(json.decode(stored));
  } catch (e) {
    // Unreadable (for example the app data was copied to another phone, where
    // the key that encrypted it does not exist). Treat as not set up.
    print("Could not read S3 settings: " + e.toString());
    _cachedConfig = null;
  }
  _configLoaded = true;
  return _cachedConfig;
}

Future<void> saveS3Config(S3Config config) async {
  await _secureStorage.write(
      key: _configStorageKey, value: json.encode(config.toJson()));
  _cachedConfig = config;
  _configLoaded = true;
  s3BackupChanged.value++;
}

/// Forgets the bucket settings on this device. Nothing in the bucket changes.
Future<void> clearS3Config() async {
  await _secureStorage.delete(key: _configStorageKey);
  _cachedConfig = null;
  _configLoaded = true;
  for (String key in [
    _lastSuccessKey,
    _lastObjectKey,
    _lastSizeKey,
    _lastErrorKey,
    _lastAttemptKey,
    _lastWarningKey,
  ]) await sharedPreferences.remove(key);
  s3BackupChanged.value++;
}

// ---------------------------------------------------------------------------
// Status (plain preferences; holds no secrets)
// ---------------------------------------------------------------------------

const String _lastSuccessKey = "s3BackupLastSuccess";
const String _lastObjectKey = "s3BackupLastObject";
const String _lastSizeKey = "s3BackupLastSize";
const String _lastErrorKey = "s3BackupLastError";
const String _lastAttemptKey = "s3BackupLastAttempt";
const String _lastWarningKey = "s3BackupLastWarning";

class S3BackupStatus {
  const S3BackupStatus({
    this.lastSuccess,
    this.lastObject,
    this.lastSize,
    this.lastError,
    this.lastAttempt,
  });
  final DateTime? lastSuccess;
  final String? lastObject;
  final int? lastSize;

  /// Why the most recent attempt failed; null when it succeeded.
  final String? lastError;
  final DateTime? lastAttempt;
}

DateTime? _readTime(String key) =>
    DateTime.tryParse(sharedPreferences.getString(key) ?? "");

S3BackupStatus getS3BackupStatus() => S3BackupStatus(
      lastSuccess: _readTime(_lastSuccessKey),
      lastObject: sharedPreferences.getString(_lastObjectKey),
      lastSize: sharedPreferences.getInt(_lastSizeKey),
      lastError: sharedPreferences.getString(_lastErrorKey),
      lastAttempt: _readTime(_lastAttemptKey),
    );

// ---------------------------------------------------------------------------
// Making a backup
// ---------------------------------------------------------------------------

const List<int> _sqliteHeader = [
  0x53, 0x51, 0x4c, 0x69, 0x74, 0x65, 0x20, 0x66, //
  0x6f, 0x72, 0x6d, 0x61, 0x74, 0x20, 0x33, 0x00,
];

/// Whether [bytes] start like an SQLite database file.
bool looksLikeSqliteDatabase(List<int> bytes) {
  if (bytes.length < 100) return false;
  for (int i = 0; i < _sqliteHeader.length; i++) {
    if (bytes[i] != _sqliteHeader[i]) return false;
  }
  return true;
}

/// Name of a backup object, without the folder. Sorts by time.
String s3BackupObjectName(DateTime time, {bool beforeRestore = false}) {
  DateTime utc = time.toUtc();
  String two(int n) => n.toString().padLeft(2, "0");
  return "cashew-${utc.year}-${two(utc.month)}-${two(utc.day)}"
      "T${two(utc.hour)}${two(utc.minute)}${two(utc.second)}Z"
      "-v$schemaVersionGlobal"
      "${beforeRestore ? "-before-restore" : ""}.sqlite";
}

/// A consistent copy of the live database. Copying the file itself could catch
/// a write half way, so SQLite writes the copy (VACUUM INTO).
Future<Uint8List> createDatabaseSnapshot() async {
  try {
    // Store the app settings in the database so a restore brings them back.
    await backupSettings();
  } catch (e) {
    print("Settings were not added to the backup: " + e.toString());
  }

  List<QueryRow> check =
      await database.customSelect("PRAGMA integrity_check").get();
  String result =
      check.isEmpty ? "no result" : check.first.data.values.first.toString();
  if (result != "ok") {
    throw S3LocalDatabaseDamaged(
        "The database on this device failed its integrity check ($result). "
        "Nothing was uploaded.");
  }

  Directory folder =
      Directory(p.join((await getTemporaryDirectory()).path, "s3_backup"));
  if (await folder.exists()) await folder.delete(recursive: true);
  await folder.create(recursive: true);
  try {
    File snapshot = File(p.join(folder.path, "snapshot.sqlite"));
    await database.customStatement("VACUUM INTO ?", [snapshot.path]);
    Uint8List bytes = await snapshot.readAsBytes();
    if (!looksLikeSqliteDatabase(bytes)) {
      throw S3BackupException("The database copy is not a valid file.");
    }
    return bytes;
  } finally {
    if (await folder.exists()) await folder.delete(recursive: true);
  }
}

bool _backupRunning = false;
bool _restoreApplied = false;

/// True while a backup is being made.
bool get isS3BackupRunning => _backupRunning;

/// Uploads a new backup and confirms it arrived. Throws on any failure; the
/// reason is also kept for the status display.
Future<S3Object> createS3Backup({bool beforeRestore = false}) async {
  if (_restoreApplied) {
    throw S3BackupException("Restart the app before making another backup.");
  }
  if (_backupRunning) throw S3BackupException("A backup is already running.");
  S3Config? config = await loadS3Config();
  if (config == null) throw S3BackupException("S3 backup is not set up.");

  _backupRunning = true;
  DateTime started = DateTime.now();
  await sharedPreferences.setString(
      _lastAttemptKey, started.toIso8601String());
  S3Client client = S3Client(config);
  try {
    Uint8List bytes = await createDatabaseSnapshot();
    String key = "${config.keyPrefix}${started.toUtc().year}/"
        "${s3BackupObjectName(started, beforeRestore: beforeRestore)}";
    await client.putObject(key, bytes, contentType: "application/vnd.sqlite3");

    // S3 already rejects an upload whose content does not match the signed
    // hash. Reading the size back also proves the object is really there.
    int? storedSize = await client.objectSize(key);
    if (storedSize != bytes.length) {
      throw S3BackupException(
          "The upload could not be confirmed: sent ${bytes.length} bytes, "
          "the bucket reports ${storedSize ?? "no object"}.");
    }

    DateTime finished = DateTime.now();
    await sharedPreferences.setString(
        _lastSuccessKey, finished.toIso8601String());
    await sharedPreferences.setString(_lastObjectKey, key);
    await sharedPreferences.setInt(_lastSizeKey, bytes.length);
    await sharedPreferences.remove(_lastErrorKey);
    return S3Object(key: key, size: bytes.length, lastModified: finished);
  } catch (e) {
    await sharedPreferences.setString(_lastErrorKey, describeS3Error(e));
    rethrow;
  } finally {
    client.close();
    _backupRunning = false;
    s3BackupChanged.value++;
  }
}

bool _appStarted = false;

/// Called when the app opens or returns to the front: makes a backup if the
/// last good one is older than [s3BackupInterval]. Never throws.
///
/// The start-up code passes [appStarted] once the database is open; calls
/// before that (the app can be resumed while still loading) do nothing.
Future<void> runS3BackupIfDue({bool appStarted = false}) async {
  if (!s3BackupSupported) return;
  if (appStarted) _appStarted = true;
  if (!_appStarted) return;
  DateTime now = DateTime.now();
  try {
    if (await loadS3Config() == null) return;
    if (_backupRunning || _restoreApplied) return;
    S3BackupStatus status = getS3BackupStatus();
    // abs(): a clock that was set back must not postpone backups for ever.
    if (status.lastSuccess != null &&
        now.difference(status.lastSuccess!).abs() < s3BackupInterval) return;
    if (status.lastAttempt != null &&
        now.difference(status.lastAttempt!).abs() < s3BackupRetryInterval)
      return;
    await createS3Backup();
  } catch (e) {
    print("Automatic S3 backup failed: " + e.toString());
    try {
      // A single failure (no signal, say) stays quiet and is retried. Speak up
      // once backups have been failing for days, at most once a day.
      DateTime? lastSuccess = _readTime(_lastSuccessKey);
      DateTime? lastWarning = _readTime(_lastWarningKey);
      bool overdue = lastSuccess == null ||
          now.difference(lastSuccess).abs() > s3BackupWarnAfter;
      bool warnedRecently = lastWarning != null &&
          now.difference(lastWarning).abs() < Duration(days: 1);
      if (overdue && !warnedRecently) {
        await sharedPreferences.setString(
            _lastWarningKey, now.toIso8601String());
        openSnackbar(SnackbarMessage(
          title: "S3 backup is not working",
          description: describeS3Error(e),
          icon: appStateSettings["outlinedIcons"]
              ? Icons.cloud_off_outlined
              : Icons.cloud_off_rounded,
          timeout: Duration(milliseconds: 7000),
        ));
      }
    } catch (e) {
      print("Could not report the S3 backup failure: " + e.toString());
    }
  }
}

// ---------------------------------------------------------------------------
// Restoring
// ---------------------------------------------------------------------------

/// Backups in the configured folder, newest first.
Future<List<S3Object>> listS3Backups() async {
  S3Config? config = await loadS3Config();
  if (config == null) throw S3BackupException("S3 backup is not set up.");
  S3Client client = S3Client(config);
  try {
    List<S3Object> backups = (await client.listObjects(prefix: config.keyPrefix))
        .where((object) => object.key.endsWith(".sqlite"))
        .toList();
    backups.sort((a, b) {
      int byTime = b.lastModified.compareTo(a.lastModified);
      return byTime != 0 ? byTime : b.key.compareTo(a.key);
    });
    return backups;
  } finally {
    client.close();
  }
}

/// Downloads [backup] and checks it is complete and an SQLite database.
Future<Uint8List> downloadS3Backup(S3Object backup) async {
  S3Config? config = await loadS3Config();
  if (config == null) throw S3BackupException("S3 backup is not set up.");
  S3Client client = S3Client(config);
  try {
    Uint8List bytes = await client.getObject(backup.key);
    if (bytes.length != backup.size) {
      throw S3BackupException(
          "The download is incomplete: got ${bytes.length} of ${backup.size} bytes.");
    }
    if (!looksLikeSqliteDatabase(bytes)) {
      throw S3BackupException("That file is not a database backup.");
    }
    return bytes;
  } finally {
    client.close();
  }
}

/// Replaces the database on this device with [bytes], the same way the
/// built-in "import backup file" does. The app must be restarted afterwards.
Future<void> applyDatabaseBackup(BuildContext context, Uint8List bytes) async {
  if (!looksLikeSqliteDatabase(bytes)) {
    throw S3BackupException("That file is not a database backup.");
  }
  await cancelAndPreventSyncOperation();
  await overwriteDefaultDB(bytes);
  _restoreApplied = true;
  await resetLanguageToSystem(context);
  await updateSettings("databaseJustImported", true,
      pagesNeedingRefresh: [], updateGlobalState: false);
}

// ---------------------------------------------------------------------------
// Messages
// ---------------------------------------------------------------------------

/// A sentence a person can act on, for any error from this feature.
String describeS3Error(Object error) {
  if (error is S3Exception) {
    String? hint = switch (error.code) {
      "InvalidAccessKeyId" => "The access key ID is not recognised.",
      "SignatureDoesNotMatch" => "The secret access key is wrong.",
      "AccessDenied" =>
        "Access denied. Check that the key may list, read and write in this bucket and folder.",
      "NoSuchBucket" => "The bucket does not exist.",
      "RequestTimeTooSkewed" => "The date or time on this device is wrong.",
      "AuthorizationHeaderMalformed" || "PermanentRedirect" =>
        "The region does not match the bucket.",
      _ => null,
    };
    return hint == null ? error.toString() : hint + " [" + error.toString() + "]";
  }
  if (error is SocketException ||
      error is http.ClientException ||
      error is HandshakeException) {
    return "Could not reach the bucket. Check the internet connection. [" +
        error.toString() +
        "]";
  }
  if (error is TimeoutException) return "The bucket did not answer in time.";
  return error.toString();
}

String formatS3Size(int bytes) {
  if (bytes < 1024) return "$bytes B";
  if (bytes < 1024 * 1024) return "${(bytes / 1024).toStringAsFixed(1)} KB";
  return "${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB";
}
