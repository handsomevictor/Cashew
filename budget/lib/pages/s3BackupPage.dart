// Settings pages for the S3 backup (fork addition). See struct/s3Backup.dart.
import 'dart:typed_data';

import 'package:budget/colors.dart';
import 'package:budget/functions.dart';
import 'package:budget/widgets/textInput.dart';
import 'package:budget/struct/s3Backup.dart';
import 'package:budget/struct/s3Client.dart';
import 'package:budget/struct/settings.dart';
import 'package:budget/widgets/button.dart';
import 'package:budget/widgets/framework/pageFramework.dart';
import 'package:budget/widgets/framework/popupFramework.dart';
import 'package:budget/widgets/globalSnackbar.dart';
import 'package:budget/widgets/openBottomSheet.dart';
import 'package:budget/widgets/openPopup.dart';
import 'package:budget/widgets/openSnackbar.dart';
import 'package:budget/widgets/settingsContainers.dart';
import 'package:budget/widgets/textWidgets.dart';
import 'package:flutter/material.dart';

IconData _icon(IconData outlined, IconData rounded) =>
    appStateSettings["outlinedIcons"] ? outlined : rounded;

String _wordedDateTime(DateTime time) =>
    getWordedDateShortMore(time, includeYear: true) +
    ", " +
    getWordedTime(null, time);

void _showError(String title, Object error) {
  openSnackbar(SnackbarMessage(
    title: title,
    description: describeS3Error(error),
    icon: _icon(Icons.warning_outlined, Icons.warning_rounded),
    timeout: Duration(milliseconds: 7000),
  ));
}

/// The row on the settings page that opens the S3 backup page.
class S3BackupSettingsEntry extends StatelessWidget {
  const S3BackupSettingsEntry({super.key});

  @override
  Widget build(BuildContext context) {
    return SettingsContainerOpenPage(
      openPage: S3BackupPage(),
      title: "S3 Backup",
      description: "Back up to your own S3 bucket",
      icon: _icon(Icons.cloud_upload_outlined, Icons.cloud_upload_rounded),
    );
  }
}

class S3BackupPage extends StatefulWidget {
  const S3BackupPage({super.key});

  @override
  State<S3BackupPage> createState() => _S3BackupPageState();
}

class _S3BackupPageState extends State<S3BackupPage> {
  bool loading = true;
  S3Config? config;

  @override
  void initState() {
    super.initState();
    s3BackupChanged.addListener(_reload);
    _reload();
  }

  @override
  void dispose() {
    s3BackupChanged.removeListener(_reload);
    super.dispose();
  }

  Future<void> _reload() async {
    S3Config? loaded = await loadS3Config();
    if (!mounted) return;
    setState(() {
      config = loaded;
      loading = false;
    });
  }

  Future<void> _backUpNow() async {
    await openLoadingPopupTryCatch(
      () async => await createS3Backup(),
      context: context,
      onSuccess: (result) {
        if (result is S3Object)
          openSnackbar(SnackbarMessage(
            title: "Backup uploaded",
            description: result.name + " (" + formatS3Size(result.size) + ")",
            icon: _icon(Icons.cloud_done_outlined, Icons.cloud_done_rounded),
          ));
      },
      onError: (error) => _showError("Backup failed", error),
    );
  }

  Future<void> _removeSettings() async {
    dynamic confirmed = await openPopup(
      context,
      icon: _icon(Icons.link_off_outlined, Icons.link_off_rounded),
      title: "Remove S3 settings?",
      description:
          "The bucket details and access key are removed from this device and automatic backups stop. Backups already in the bucket are kept.",
      onCancel: () => popRoute(context, false),
      onCancelLabel: "Cancel",
      onSubmit: () => popRoute(context, true),
      onSubmitLabel: "Remove",
    );
    if (confirmed == true) await clearS3Config();
  }

  List<Widget> _notSetUp() {
    return [
      Padding(
        padding:
            const EdgeInsetsDirectional.symmetric(horizontal: 20, vertical: 8),
        child: TextFont(
          text:
              "Keeps a copy of all your data in an Amazon S3 bucket that you own.\n\n"
              "A new backup file is added about once a day when you open the app. "
              "Older backups are never changed or deleted, so the history stays.\n\n"
              "You need a bucket and an access key that may list, read and write in it. "
              "The key is stored only on this device.",
          fontSize: 15,
          maxLines: 20,
        ),
      ),
      SizedBox(height: 10),
      Padding(
        padding: const EdgeInsetsDirectional.symmetric(horizontal: 20),
        child: Button(
          label: "Set up",
          onTap: () => pushRoute(context, S3BackupSetupPage()),
        ),
      ),
    ];
  }

  List<Widget> _setUp(S3Config config) {
    S3BackupStatus status = getS3BackupStatus();
    DateTime? lastSuccess = status.lastSuccess;
    bool overdue = lastSuccess == null ||
        DateTime.now().difference(lastSuccess).abs() > s3BackupWarnAfter;
    Color warningColor = Theme.of(context).colorScheme.error;
    return [
      SettingsHeader(title: "Status"),
      SettingsContainer(
        title: "Last backup",
        description: lastSuccess == null
            ? "No backup has been made yet"
            : _wordedDateTime(lastSuccess) +
                (status.lastSize == null
                    ? ""
                    : " · " + formatS3Size(status.lastSize!)) +
                (overdue ? "\nThat is more than 3 days ago." : ""),
        descriptionColor: overdue ? warningColor : null,
        icon: overdue
            ? _icon(Icons.cloud_off_outlined, Icons.cloud_off_rounded)
            : _icon(Icons.cloud_done_outlined, Icons.cloud_done_rounded),
      ),
      if (status.lastError != null)
        SettingsContainer(
          title: "The last attempt failed",
          description: (status.lastAttempt == null
                  ? ""
                  : _wordedDateTime(status.lastAttempt!) + "\n") +
              status.lastError!,
          descriptionColor: warningColor,
          icon: _icon(Icons.warning_outlined, Icons.warning_rounded),
        ),
      SettingsContainer(
        title: "Back up now",
        description: "Automatic backups run about once a day",
        icon: _icon(Icons.backup_outlined, Icons.backup_rounded),
        onTap: _backUpNow,
      ),
      SettingsContainer(
        title: "Restore from a backup",
        description: "Replace the data on this device",
        icon: _icon(Icons.settings_backup_restore_outlined,
            Icons.settings_backup_restore_rounded),
        onTap: () => pushRoute(context, S3RestorePage()),
      ),
      SettingsHeader(title: "Bucket"),
      SettingsContainer(
        title: config.bucket,
        description: config.region +
            (config.prefix.isEmpty ? "" : " · folder " + config.prefix) +
            (config.endpoint.isEmpty ? "" : "\n" + config.endpoint),
        icon: _icon(Icons.inventory_2_outlined, Icons.inventory_2_rounded),
        onTap: () => pushRoute(context, S3BackupSetupPage(existing: config)),
      ),
      SettingsContainer(
        title: "Remove S3 settings",
        description: "Backups in the bucket are kept",
        icon: _icon(Icons.link_off_outlined, Icons.link_off_rounded),
        onTap: _removeSettings,
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    return PageFramework(
      dragDownToDismiss: true,
      title: "S3 Backup",
      listWidgets: loading
          ? []
          : config == null
              ? _notSetUp()
              : _setUp(config!),
    );
  }
}

/// Enter or change the bucket details. Nothing is saved until the bucket has
/// answered a signed request with them.
class S3BackupSetupPage extends StatefulWidget {
  const S3BackupSetupPage({this.existing, super.key});
  final S3Config? existing;

  @override
  State<S3BackupSetupPage> createState() => _S3BackupSetupPageState();
}

class _S3BackupSetupPageState extends State<S3BackupSetupPage> {
  late String accessKeyId = widget.existing?.accessKeyId ?? "";
  late String secretAccessKey = widget.existing?.secretAccessKey ?? "";
  late String bucket = widget.existing?.bucket ?? "";
  late String region = widget.existing?.region ?? "";
  late String prefix = widget.existing?.prefix ?? s3BackupDefaultFolder;
  late String endpoint = widget.existing?.endpoint ?? "";

  Future<void> _edit({
    required String title,
    required String subtitle,
    required String current,
    required String placeholder,
    required bool secret,
    required void Function(String value) onSet,
  }) async {
    dynamic entered = await openBottomSheet(
      context,
      popupWithKeyboard: true,
      PopupFramework(
        title: title,
        subtitle: subtitle,
        child: _S3FieldInput(
          initialValue: current,
          placeholder: placeholder,
          secret: secret,
        ),
      ),
    );
    if (entered is String && mounted) setState(() => onSet(entered.trim()));
  }

  Widget _field({
    required String title,
    required String value,
    required IconData icon,
    required String subtitle,
    required String placeholder,
    required void Function(String value) onSet,
    String notSet = "Not set",
    bool secret = false,
  }) {
    return SettingsContainer(
      title: title,
      description: value.isEmpty
          ? notSet
          : secret
              ? "•" * 12
              : value,
      icon: icon,
      onTap: () => _edit(
        title: title,
        subtitle: subtitle,
        // A saved secret is never shown again; typing replaces it.
        current: secret ? "" : value,
        placeholder: placeholder,
        secret: secret,
        onSet: (text) {
          if (secret && text.isEmpty) return;
          onSet(text);
        },
      ),
    );
  }

  Future<void> _save() async {
    List<String> missing = [
      if (accessKeyId.isEmpty) "access key ID",
      if (secretAccessKey.isEmpty) "secret access key",
      if (bucket.isEmpty) "bucket",
      if (region.isEmpty) "region",
    ];
    if (missing.isNotEmpty) {
      openSnackbar(SnackbarMessage(
        title: "Something is missing",
        description: "Enter the " + missing.join(", ") + ".",
        icon: _icon(Icons.warning_outlined, Icons.warning_rounded),
      ));
      return;
    }
    S3Config config = S3Config(
      accessKeyId: accessKeyId,
      secretAccessKey: secretAccessKey,
      bucket: bucket,
      region: region,
      prefix: S3Config.cleanPrefix(prefix),
      endpoint: S3Config.cleanEndpoint(endpoint),
    );

    // 1. The bucket must answer a signed list request before anything is saved.
    dynamic reachable = await openLoadingPopupTryCatch(
      () async {
        S3Client client = S3Client(config);
        try {
          await client.listObjects(
              prefix: config.keyPrefix, maxKeys: 1, firstPageOnly: true);
        } finally {
          client.close();
        }
        return true;
      },
      context: context,
      onError: (error) => _showError("Could not open the bucket", error),
    );
    if (reachable != true) return;
    await saveS3Config(config);

    // 2. Make the first backup straight away, which also proves writing works.
    dynamic uploaded = await openLoadingPopupTryCatch(
      () async => await createS3Backup(),
      context: context,
      onError: (error) => _showError(
          "Settings saved, but the first backup failed", error),
    );
    if (uploaded is S3Object) {
      openSnackbar(SnackbarMessage(
        title: "S3 backup is set up",
        description: "First backup uploaded (" +
            formatS3Size(uploaded.size) +
            ")",
        icon: _icon(Icons.cloud_done_outlined, Icons.cloud_done_rounded),
      ));
    }
    if (mounted) popRoute(context);
  }

  @override
  Widget build(BuildContext context) {
    return PageFramework(
      dragDownToDismiss: true,
      title: "S3 Bucket",
      listWidgets: [
        _field(
          title: "Access key ID",
          value: accessKeyId,
          icon: _icon(Icons.badge_outlined, Icons.badge_rounded),
          subtitle: "Of a key that may only use this bucket",
          placeholder: "AKIA...",
          onSet: (value) => accessKeyId = value,
        ),
        _field(
          title: "Secret access key",
          value: secretAccessKey,
          secret: true,
          icon: _icon(Icons.key_outlined, Icons.key_rounded),
          subtitle: "Stored only on this device",
          placeholder: "Secret access key",
          onSet: (value) => secretAccessKey = value,
        ),
        _field(
          title: "Bucket",
          value: bucket,
          icon: _icon(Icons.inventory_2_outlined, Icons.inventory_2_rounded),
          subtitle: "The bucket's name",
          placeholder: "my-bucket",
          onSet: (value) => bucket = value,
        ),
        _field(
          title: "Region",
          value: region,
          icon: _icon(Icons.public_outlined, Icons.public_rounded),
          subtitle: "The region the bucket is in",
          placeholder: "eu-west-3",
          onSet: (value) => region = value,
        ),
        _field(
          title: "Folder",
          value: prefix,
          notSet: "Top of the bucket",
          icon: _icon(Icons.folder_outlined, Icons.folder_rounded),
          subtitle: "Backups go into this folder of the bucket",
          placeholder: s3BackupDefaultFolder,
          onSet: (value) => prefix = S3Config.cleanPrefix(value),
        ),
        _field(
          title: "Endpoint",
          value: endpoint,
          notSet: "Amazon S3 (default)",
          icon: _icon(Icons.dns_outlined, Icons.dns_rounded),
          subtitle:
              "Leave empty for Amazon S3. Only for another S3-compatible service.",
          placeholder: "https://...",
          onSet: (value) => endpoint = S3Config.cleanEndpoint(value),
        ),
        SizedBox(height: 15),
        Padding(
          padding: const EdgeInsetsDirectional.symmetric(horizontal: 20),
          child: Button(
            label: "Save and back up now",
            onTap: _save,
          ),
        ),
      ],
    );
  }
}

/// One text field in a bottom sheet. Access keys must arrive exactly as typed
/// or pasted, so the keyboard's suggestions, corrections and capitalisation are
/// off (the password keyboard type also stops keyboards learning the text),
/// and the secret is hidden while it is entered.
class _S3FieldInput extends StatefulWidget {
  const _S3FieldInput({
    required this.initialValue,
    required this.placeholder,
    required this.secret,
  });
  final String initialValue;
  final String placeholder;
  final bool secret;

  @override
  State<_S3FieldInput> createState() => _S3FieldInputState();
}

class _S3FieldInputState extends State<_S3FieldInput> {
  late String input = widget.initialValue;

  void _submit() => popRoute(context, input);

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        TextInput(
          labelText: widget.placeholder,
          initialValue: widget.initialValue,
          autoFocus: true,
          obscureText: widget.secret,
          autocorrect: false,
          keyboardType: TextInputType.visiblePassword,
          textCapitalization: TextCapitalization.none,
          icon: widget.secret
              ? _icon(Icons.key_outlined, Icons.key_rounded)
              : _icon(Icons.edit_outlined, Icons.edit_rounded),
          padding: EdgeInsetsDirectional.zero,
          onChanged: (text) => input = text,
          onEditingComplete: _submit,
        ),
        SizedBox(height: 15),
        Button(label: "Set", onTap: _submit),
      ],
    );
  }
}

/// Lists the backups in the bucket and restores the chosen one.
class S3RestorePage extends StatefulWidget {
  const S3RestorePage({super.key});

  @override
  State<S3RestorePage> createState() => _S3RestorePageState();
}

class _S3RestorePageState extends State<S3RestorePage> {
  List<S3Object>? backups;
  String? error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      List<S3Object> found = await listS3Backups();
      if (mounted) setState(() => backups = found);
    } catch (e) {
      if (mounted) setState(() => error = describeS3Error(e));
    }
  }

  Future<void> _restore(S3Object backup) async {
    dynamic confirmed = await openPopup(
      context,
      icon: _icon(Icons.warning_outlined, Icons.warning_rounded),
      title: "Replace the data on this device?",
      description: "Everything in the app is replaced by the backup from " +
          _wordedDateTime(backup.lastModified) +
          ".\n\nThe current data is uploaded as one more backup first, so this can be undone.",
      onCancel: () => popRoute(context, false),
      onCancelLabel: "Cancel",
      onSubmit: () => popRoute(context, true),
      onSubmitLabel: "Restore",
    );
    if (confirmed != true) return;

    dynamic restored = await openLoadingPopupTryCatch(
      () async {
        // Download and check the backup before touching anything.
        Uint8List bytes = await downloadS3Backup(backup);
        // Keep what is on the device now. If that copy cannot be uploaded the
        // restore stops here and nothing has changed. The one exception is a
        // damaged local database: there is nothing usable to keep, and a
        // restore is exactly what is needed.
        try {
          await createS3Backup(beforeRestore: true);
        } on S3LocalDatabaseDamaged catch (e) {
          print("Restoring over a damaged database: " + e.toString());
        }
        await applyDatabaseBackup(context, bytes);
        return true;
      },
      context: context,
      onError: (error) =>
          _showError("Nothing was changed: the restore failed", error),
    );
    if (restored == true) {
      restartAppPopup(
        context,
        description: "Restart the app to load the restored data.",
        codeBlock: backup.name,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    List<S3Object>? found = backups;
    return PageFramework(
      dragDownToDismiss: true,
      title: "Restore",
      listWidgets: [
        if (error != null)
          SettingsContainer(
            title: "Could not list the backups",
            description: error,
            descriptionColor: Theme.of(context).colorScheme.error,
            icon: _icon(Icons.warning_outlined, Icons.warning_rounded),
          )
        else if (found == null)
          Padding(
            padding: const EdgeInsetsDirectional.only(top: 40),
            child: Center(child: CircularProgressIndicator()),
          )
        else if (found.isEmpty)
          SettingsContainer(
            title: "No backups in this folder yet",
            icon: _icon(Icons.cloud_off_outlined, Icons.cloud_off_rounded),
          )
        else ...[
          Padding(
            padding: const EdgeInsetsDirectional.symmetric(
                horizontal: 20, vertical: 8),
            child: TextFont(
              text: "${found.length} backup${found.length == 1 ? "" : "s"}, "
                  "newest first. Tap one to restore it.",
              fontSize: 14,
              maxLines: 3,
              textColor: getColor(context, "textLight"),
            ),
          ),
          for (S3Object backup in found)
            SettingsContainer(
              title: _wordedDateTime(backup.lastModified),
              description: formatS3Size(backup.size) +
                  (backup.name.contains("-before-restore")
                      ? " · saved before a restore"
                      : ""),
              icon: _icon(Icons.description_outlined, Icons.description_rounded),
              onTap: () => _restore(backup),
            ),
        ],
      ],
    );
  }
}
