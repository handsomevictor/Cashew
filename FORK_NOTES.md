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
- 你的记账数据：数据只在手机本地，APK 和仓库里都没有。

## 已知限制

- **Google 登录和 Drive 同步不可用。** 登录会报错误码 10：这把签名密钥没有在任何 Google Cloud 项目里登记。要启用需自建 Google Cloud 项目、登记包名和密钥的 SHA-1，并替换 `google-services.json`。
- **共享预算不可用**，它依赖上游作者的 Firebase 后端。
- 包名仍是官方的 `com.budget.tracker_app`，同一台手机上不能与 Play 商店的官方版共存。
- 只发布 arm64 的包。
