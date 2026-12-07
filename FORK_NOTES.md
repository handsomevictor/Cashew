# 本 fork 说明

这是 [jameskokoska/Cashew](https://github.com/jameskokoska/Cashew) 的个人 fork，用于自己编译、自己安装的 Android 版本。这里发布的 APK 是非官方的个人构建，不是 Cashew 官方版本。

## 和上游的差别

| 改动 | 文件 |
|---|---|
| 用 fvm 固定 Flutter 3.19.6（与 `pubspec.lock` 对应） | `budget/.fvmrc` |
| 应用内更新：关于页的 "Check for updates" 按钮 | `budget/lib/widgets/appUpdate.dart`、`budget/lib/pages/aboutPage.dart` |
| 调起系统安装器的原生代码 | `budget/android/app/src/main/kotlin/com/example/budget/MainActivity.kt` |
| "安装未知应用"权限和 FileProvider | `budget/android/app/src/main/AndroidManifest.xml`、`res/xml/app_update_paths.xml` |
| 发布脚本 | `scripts/release_android.sh` |
| 备份到自己的 S3 bucket | `budget/lib/struct/s3Client.dart`、`budget/lib/struct/s3Backup.dart`、`budget/lib/pages/s3BackupPage.dart`，以及 `main.dart`、`navigationFramework.dart`、`settingsPage.dart`、`accountAndBackup.dart` 里各几行接入代码 |
| S3 备份用到的依赖：`crypto`、`http`、`xml`（原本就在依赖树里，只是改为直接声明）和新增的 `flutter_secure_storage`。后者使间接依赖 `js` 从 0.7.1 降到 0.6.7（只影响 web 版），其余锁定版本不变 | `budget/pubspec.yaml`、`budget/pubspec.lock` |
| S3 客户端的测试 | `budget/test/s3_client_test.dart` |

其余代码与上游一致。

## 应用内更新怎么工作

1. 按钮请求本仓库的最新 Release（`api.github.com/repos/<owner>/<repo>/releases/latest`，地址写在 `appUpdate.dart` 里）。
2. Release 的 tag 形如 `build-26120722`，末尾数字就是 Android 的 versionCode。它比手机上已装的大，才提示有更新。
3. 确认后下载 Release 里的 `.apk`，校验大小，交给系统安装器；系统会再让你确认一次。
4. Android 只接受与已装版本**同一把密钥签名**的 APK，所以别人即使能往仓库发 Release，也替换不了你手机上的 app。

第一次使用时，系统会要求给 Cashew 打开"允许安装未知应用"，只需一次。

仓库里还没有任何 Release 时，按钮提示 "No release has been published yet"。

## 发布新版本

前提：改动已 commit 并 push；`fvm` 和 `gh` 在 PATH 上；签名文件就位（见下一节）。

```bash
scripts/release_android.sh               # 编包并发布
scripts/release_android.sh --build-only  # 只编包，不发布
```

脚本做的事：

1. 检查工作区干净、当前提交已 push、目标仓库是 fork 而不是上游。
2. 把当前提交检出到 `/Users/Shared/cashew-build`（git worktree），在那里编 arm64 的 release 包。
3. 解包扫描 APK，里面如果还有本机用户的家目录路径就中止，不发布。
4. 用 `gh release create` 发布，tag 为 `build-<versionCode>`。

然后在手机上打开 Cashew → More → About → Check for updates。

### 版本号

versionCode 默认取 UTC 时间的 `YYMMDDHH`（例如 `26120722`），天然递增，不用手动记。同一小时内要发第二个版本时，用 `BUILD_NUMBER=<更大的数>` 指定。versionName 沿用 `pubspec.yaml`。

### 为什么不在项目目录里直接编

Flutter 会把项目的绝对路径写进每个 release 包（`libapp.so` 里的 `dart_plugin_registrant.dart` 路径）。在家目录下编，公开的 APK 里就会带上本机用户名和所在文件夹的名字。换到 `/Users/Shared/cashew-build` 之后，包里的路径只剩这个中性目录。

构建目录可以随时整个删掉，下次发布会自动重建（首次构建会慢几分钟）。删除后在仓库里执行一次 `git worktree prune`。可用 `BUILD_DIR=<路径>` 换位置，路径里不要含个人信息。

## 备份到自己的 S3

目的：手机丢了、坏了、app 被卸载了，记账历史都还在。入口在 Cashew → More → Settings → 最下面 Backups 里的 **S3 Backup**。

### 它做什么

- 每次备份把整个数据库存成 bucket 里的**一个新文件**，文件名带时间，例如
  `cashew-backups/2026/cashew-2026-12-08T091500Z-v46.sqlite`（时间是 UTC，`v46` 是数据库结构版本）。
- **从不覆盖、从不删除** bucket 里已有的文件。坏的备份不可能顶掉好的备份。
- 打开 app 或切回 app 时，如果上一次成功备份已超过 20 小时，就自动再备份一次。也可以随时点 "Back up now"。
- 上传前先让 SQLite 自检数据库（`PRAGMA integrity_check`），再由 SQLite 导出一份一致的副本（`VACUUM INTO`）。S3 会校验内容的 SHA-256；上传后 app 再向 bucket 查一次文件大小，对得上才算成功。
- 设置页显示上一次成功备份的时间和大小。失败原因会显示在同一页；连续 3 天没有成功备份时，打开 app 会弹出提示。

最多会丢多少：上一次成功备份之后新记的账，正常使用下不超过一天。

备份文件就是标准的 Cashew 数据库文件。即使以后不再用这个 fork，从 bucket 下载任意一个 `.sqlite`，用官方 Cashew 的 "Import Data File" 也能读回来。

### 准备 bucket 和访问密钥

以下都在 AWS 控制台里由你本人完成。

1. 新建一个 bucket（保持默认的"阻止所有公开访问"）。建议打开**版本控制**（Bucket Versioning），这样即使密钥泄露被人覆盖文件，旧版本也还在。
2. 新建一个 IAM 用户，只给它下面这条策略，然后为它创建访问密钥。把 `你的bucket名` 换掉；如果在 app 里改了文件夹名，`cashew-backups` 也要相应替换。

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": "s3:ListBucket",
      "Resource": "arn:aws:s3:::你的bucket名",
      "Condition": { "StringLike": { "s3:prefix": "cashew-backups/*" } }
    },
    {
      "Effect": "Allow",
      "Action": ["s3:PutObject", "s3:GetObject"],
      "Resource": "arn:aws:s3:::你的bucket名/cashew-backups/*"
    }
  ]
}
```

这把密钥只能在这一个文件夹里列出、读、写，**没有删除权限**，也碰不到账号里的其他东西。

3. 在 app 的 S3 Backup 页点 "Set up"，填 Access key ID、Secret access key、Bucket、Region（如 `eu-west-3`），Folder 默认 `cashew-backups`，Endpoint 留空。点 "Save and back up now"：app 先向 bucket 发一次带签名的请求，通了才保存，然后马上做第一次备份。

### 密钥存在哪

只存在手机上的系统安全存储里（Android Keystore 加密）。它不在仓库里、不在 APK 里，也不在 app 的普通设置里，所以**不会被打包进备份文件**。换手机后需要重新输入一次。

### 恢复

S3 Backup → "Restore from a backup"，列表按时间从新到旧，点一个即可。恢复前 app 会先把手机上当前的数据再上传一份（文件名带 `-before-restore`），所以恢复可以反悔；这份上传失败的话恢复会中止，手机上什么都不变。恢复后按提示重启 app。

换新手机时：装好 app → 跳过登录 → 配好 S3 → Restore。

### 费用和清理

一个备份大约几百 KB 到几 MB，每天一个，一年也就几百 MB 量级，S3 标准存储的费用可以忽略。app 自己不清理旧备份；想控制数量可以在 bucket 上配生命周期规则（例如把 90 天前的转入更便宜的存储类别），**不要**配成全部自动删除。

### 还需要你自己留意的

- AWS 账号本身是这套备份的前提：账号被关闭或 bucket 被删，备份也就没了。
- 偶尔打开 S3 Backup 页看一眼 "Last backup" 的时间。
- 已验证的范围：请求签名用 AWS 文档里的官方样例逐条核对过；上传、列表、下载、备份、恢复、自动备份和失败提示都在模拟器上对着本机的 S3 兼容服务实测过。

### 跑测试

```bash
cd budget
fvm flutter test test/s3_client_test.dart
```

签名和编码的测试不需要网络。设置 `S3_TEST_ENDPOINT`、`S3_TEST_BUCKET`、`S3_TEST_ACCESS_KEY`、`S3_TEST_SECRET_KEY` 四个环境变量后，还会对那个服务做一轮真实的上传、列表、下载。

## 签名密钥

- `budget/android/key.properties`：密钥库密码和别名
- `budget/android/app/keystore.jks`：密钥库

两个文件都被 `.gitignore` 忽略，**绝不能提交**。构建目录里只有指向它们的符号链接，文件本身不离开仓库目录。

**务必备份这两个文件。** 丢了就无法再给已装的 app 出更新，只能卸载重装，本地数据会清空。泄露了的话，拿到的人可以签出能覆盖安装你手机上 app 的更新包。

## 公开了什么，没公开什么

公开（任何人可见、可下载）：

- 本分支的源码，包括写在代码里的 Release 查询地址（就是本仓库的公开地址）。
- Release 里的 APK。里面有上游作者的 Firebase 配置（上游仓库本来就公开）和签名证书的公开部分（`CN=Cashew Local Build`）。

没有公开：

- 签名密钥和密码。
- 任何账号凭证、令牌或私有地址。
- 你的记账数据：只在手机本地和你自己的 S3 bucket 里，APK 和仓库里都没有。
- S3 的 bucket 名、地址和访问密钥：只在手机上输入和保存。

## 已知限制

- S3 备份是单机备份，不是多设备同步：两台手机同时用同一个 bucket 不会互相合并数据。
- **Google 登录和 Drive 同步不可用。** 登录会报错误码 10：这把签名密钥没有在任何 Google Cloud 项目里登记。要启用需自建 Google Cloud 项目、登记包名和密钥的 SHA-1，并替换 `google-services.json`。
- **共享预算不可用**，它依赖上游作者的 Firebase 后端。
- 包名仍是官方的 `com.budget.tracker_app`，同一台手机上不能与 Play 商店的官方版共存。
- 只发布 arm64 的包。
