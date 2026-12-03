#!/usr/bin/env bash
set -euo pipefail

# The repository intentionally does not commit Flutter's generated platform
# directories. CI and release jobs call this script before dependency setup so
# the generated shell is always reproducible.
flutter create --platforms=android,ios --project-name momo_box .

# `flutter create` restores its template widget test when this repository has
# no file at that path. That template references `MyApp`, which this app does
# not define, so keep CI focused on the repository's maintained test suite.
rm -f test/widget_test.dart

# Android 16 is the minimum supported OS (API 36). Compile and target
# Android 17 (API 37) so CI catches Android 17 behavior changes as well.
# iOS uses the deployment-target version directly.
export MOMO_ANDROID_MIN_SDK=36
export MOMO_ANDROID_COMPILE_SDK=37
export MOMO_ANDROID_TARGET_SDK=37
export MOMO_IOS_DEPLOYMENT_TARGET=27.0
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export MOMO_ANDROID_NOTIFICATION_RULES="$script_dir/android-notification-rules.pro"
export MOMO_MOBILE_ICONS="$script_dir/mobile-icons"

python3 - <<'PY'
from pathlib import Path
import os
import plistlib
import re
import shutil

ANDROID_MIN_SDK = os.environ['MOMO_ANDROID_MIN_SDK']
ANDROID_COMPILE_SDK = os.environ['MOMO_ANDROID_COMPILE_SDK']
ANDROID_TARGET_SDK = os.environ['MOMO_ANDROID_TARGET_SDK']
IOS_DEPLOYMENT_TARGET = os.environ['MOMO_IOS_DEPLOYMENT_TARGET']
APP_DISPLAY_NAME = 'MoMo_Box'
mobile_icons = Path(os.environ['MOMO_MOBILE_ICONS'])

# These PNGs use the default palette's all_inbox_rounded mark, rotated clockwise.
shutil.copytree(mobile_icons / 'android-res', 'android/app/src/main/res', dirs_exist_ok=True)
shutil.copytree(
    mobile_icons / 'ios-appiconset',
    'ios/Runner/Assets.xcassets/AppIcon.appiconset',
    dirs_exist_ok=True,
)

manifest = Path('android/app/src/main/AndroidManifest.xml')
if manifest.exists():
    text = manifest.read_text()
    text, replacements = re.subn(
        r'(<application\b[^>]*?\bandroid:label=)"[^"]*"',
        rf'\1"{APP_DISPLAY_NAME}"',
        text,
        count=1,
    )
    if replacements != 1:
        raise SystemExit('Unable to locate Android application label in generated manifest.')
    if 'android:usesCleartextTraffic="true"' not in text:
        text, replacements = re.subn(
            r'(?m)^([ \t]*<application\b)',
            r'\1\n        android:usesCleartextTraffic="true"',
            text,
            count=1,
        )
        if replacements != 1:
            raise SystemExit('Unable to locate Android <application> for cleartext NAS access.')
    permissions = (
        '    <uses-permission android:name="android.permission.INTERNET" />\n'
        '    <uses-permission android:name="android.permission.ACCESS_LOCAL_NETWORK" />\n'
        '    <uses-permission android:name="android.permission.POST_NOTIFICATIONS" />\n'
        '    <uses-permission android:name="android.permission.RECEIVE_BOOT_COMPLETED" />\n'
        '    <uses-permission android:name="android.permission.CAMERA" />\n'
        '    <uses-feature android:name="android.hardware.camera" android:required="false" />\n'
        '    <uses-feature android:name="android.hardware.camera.autofocus" android:required="false" />\n'
    )
    missing_permissions = ''.join(
        line for line in permissions.splitlines(keepends=True)
        if line.strip() not in text
    )
    if missing_permissions:
        text, replacements = re.subn(
            r'(?m)^([ \t]*<application\b)',
            missing_permissions + r'\1',
            text,
            count=1,
        )
        if replacements != 1:
            raise SystemExit('Unable to locate Android <application> in generated manifest.')

    receivers = '''
        <receiver android:exported="false" android:name="com.dexterous.flutterlocalnotifications.ScheduledNotificationReceiver" />
        <receiver android:exported="false" android:name="com.dexterous.flutterlocalnotifications.ScheduledNotificationBootReceiver">
            <intent-filter>
                <action android:name="android.intent.action.BOOT_COMPLETED" />
                <action android:name="android.intent.action.MY_PACKAGE_REPLACED" />
                <action android:name="android.intent.action.QUICKBOOT_POWERON" />
                <action android:name="com.htc.intent.action.QUICKBOOT_POWERON" />
            </intent-filter>
        </receiver>'''
    if 'ScheduledNotificationReceiver' not in text:
        text, replacements = re.subn(
            r'(?m)^[ \t]*</application>',
            receivers + '\n    </application>',
            text,
            count=1,
        )
        if replacements != 1:
            raise SystemExit('Unable to locate Android </application> in generated manifest.')
    manifest.write_text(text)

keep = Path('android/app/src/main/res/values/keep.xml')
keep.parent.mkdir(parents=True, exist_ok=True)
keep.write_text('''<?xml version="1.0" encoding="utf-8"?>
<resources xmlns:tools="http://schemas.android.com/tools"
    tools:keep="@mipmap/ic_launcher" />
''')

proguard = Path('android/app/proguard-rules.pro')
rules = Path(os.environ['MOMO_ANDROID_NOTIFICATION_RULES']).read_text().strip()
begin = '# BEGIN MomoBox notification serialization'
end = '# END MomoBox notification serialization'
managed_rules = begin + '\n' + rules + '\n' + end
text = proguard.read_text() if proguard.exists() else '# App release rules\n'
if begin in text:
    if end not in text:
        raise SystemExit('Incomplete MomoBox notification ProGuard block.')
    text = re.sub(re.escape(begin) + r'.*?' + re.escape(end),
                  lambda _: managed_rules, text, flags=re.DOTALL)
else:
    text = text.rstrip() + '\n\n' + managed_rules + '\n'
proguard.write_text(text)

for gradle in (Path('android/app/build.gradle'), Path('android/app/build.gradle.kts')):
    if not gradle.exists():
        continue
    text = gradle.read_text()

    # Flutter templates have used both Groovy and Kotlin DSL spellings over
    # time. Pin all Android SDK levels so a generated shell cannot silently
    # fall back to the template's older defaults.
    replacements = (
        (r'(?m)^(\s*compileSdk(?:Version)?\s*(?:=\s*|\s+)).*$', r'\g<1>' + ANDROID_COMPILE_SDK),
        (r'(?m)^(\s*targetSdk(?:Version)?\s*(?:=\s*|\s+)).*$', r'\g<1>' + ANDROID_TARGET_SDK),
        (r'(?m)^(\s*minSdk(?:Version)?\s*(?:=\s*|\s+)).*$', r'\g<1>' + ANDROID_MIN_SDK),
    )
    for pattern, replacement in replacements:
        text = re.sub(pattern, replacement, text)
    # Keep desugaring because flutter_local_notifications uses Java 8 APIs
    # for scheduled notifications; this is a plugin build requirement, not an
    # Android 8 compatibility branch.
    if 'coreLibraryDesugaringEnabled' not in text and 'isCoreLibraryDesugaringEnabled' not in text:
        if gradle.suffix == '.kts':
            text = text.replace('compileOptions {', 'compileOptions {\n        isCoreLibraryDesugaringEnabled = true', 1)
        else:
            text = text.replace('compileOptions {', 'compileOptions {\n        coreLibraryDesugaringEnabled true', 1)
    if 'desugar_jdk_libs' not in text:
        if gradle.suffix == '.kts':
            dependency = '    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.0.3")\n'
        else:
            dependency = '    coreLibraryDesugaring "com.android.tools:desugar_jdk_libs:2.0.3"\n'
        if 'dependencies {' in text:
            text = text.replace('dependencies {', 'dependencies {\n' + dependency, 1)
        else:
            text += '\n\ndependencies {\n' + dependency + '}\n'

    if 'proguardFiles' not in text:
        if gradle.suffix == '.kts':
            text = re.sub(
                r'(?m)^(\s*release\s*\{)',
                r'\g<1>\n            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")',
                text,
                count=1,
            )
        else:
            text = re.sub(
                r'(?m)^(\s*release\s*\{)',
                r"\g<1>\n            proguardFiles getDefaultProguardFile('proguard-android-optimize.txt'), 'proguard-rules.pro'",
                text,
                count=1,
            )
    gradle.write_text(text)

gradle_props = Path('android/gradle.properties')
if gradle_props.exists():
    text = gradle_props.read_text()
    if 'kotlin.jvm.target.validation.mode' not in text:
        text += '\n# Prevent plugin JVM target mismatch errors (e.g. Java 11 vs Kotlin 1.8)\nkotlin.jvm.target.validation.mode=warning\n'
        gradle_props.write_text(text)

for root_gradle in (Path('android/build.gradle'), Path('android/build.gradle.kts')):
    if not root_gradle.exists():
        continue
    text = root_gradle.read_text()
    if 'tasks.withType' not in text or 'jvmTarget' not in text:
        if root_gradle.suffix == '.kts':
            subproject_config = '''
subprojects {
    tasks.withType<org.jetbrains.kotlin.gradle.tasks.KotlinCompile>().configureEach {
        compilerOptions.jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17)
    }
}
subprojects {
    val updateCompileSdk = {
        val androidExt = extensions.findByName("android")
        if (androidExt != null) {
            try {
                val getCompileSdk = androidExt.javaClass.getMethod("getCompileSdk")
                val currentSdk = getCompileSdk.invoke(androidExt) as? Int
                if (currentSdk == null || currentSdk < 36) {
                    try {
                        androidExt.javaClass.getMethod("setCompileSdk", java.lang.Integer::class.java).invoke(androidExt, 36)
                    } catch (_: Throwable) {
                        try {
                            androidExt.javaClass.getMethod("setCompileSdkVersion", java.lang.Integer.TYPE).invoke(androidExt, 36)
                        } catch (_: Throwable) {}
                    }
                }
            } catch (_: Throwable) {
                try {
                    val getCompileSdkVersion = androidExt.javaClass.getMethod("getCompileSdkVersion")
                    val currentSdkStr = getCompileSdkVersion.invoke(androidExt)?.toString() ?: ""
                    val num = currentSdkStr.filter { it.isDigit() }.toIntOrNull()
                    if (num == null || num < 36) {
                        androidExt.javaClass.getMethod("compileSdkVersion", java.lang.Integer.TYPE).invoke(androidExt, 36)
                    }
                } catch (_: Throwable) {}
            }
        }
    }
    if (state.executed) {
        updateCompileSdk()
    } else {
        afterEvaluate {
            updateCompileSdk()
        }
    }
}
'''
        else:
            subproject_config = '''
subprojects {
    tasks.withType(org.jetbrains.kotlin.gradle.tasks.KotlinCompile).configureEach {
        kotlinOptions {
            jvmTarget = '17'
        }
    }
}
subprojects {
    def updateCompileSdk = {
        if (project.extensions.findByName("android") != null) {
            try {
                def currentSdk = null
                try {
                    currentSdk = project.android.compileSdk
                } catch (Exception ignored) {
                    try {
                        def sdkStr = project.android.compileSdkVersion?.toString()?.replaceAll("[^0-9]", "")
                        if (sdkStr) currentSdk = Integer.parseInt(sdkStr)
                    } catch (Exception ignored2) {}
                }
                if (currentSdk == null || currentSdk < 36) {
                    try {
                        project.android.compileSdk = 36
                    } catch (Exception ignored) {
                        project.android.compileSdkVersion = 36
                    }
                }
            } catch (Exception ignored) {}
        }
    }
    if (project.state.executed) {
        updateCompileSdk()
    } else {
        project.afterEvaluate {
            updateCompileSdk()
        }
    }
}
'''
        text += subproject_config
        root_gradle.write_text(text)

# Keep iOS project, CocoaPods, and Flutter framework metadata aligned with the
# same minimum supported OS. These files are generated and therefore patched
# on every CI/release run rather than committed to the repository.
podfile = Path('ios/Podfile')
if podfile.exists():
    text = podfile.read_text()
    if re.search(r'(?m)^\s*platform :ios,', text):
        text = re.sub(
            r"(?m)^(\s*platform :ios,\s*)['\"][^'\"]+['\"](.*)$",
            r"\g<1>'" + IOS_DEPLOYMENT_TARGET + r"'\g<2>",
            text,
            count=1,
        )
    else:
        text = "platform :ios, '" + IOS_DEPLOYMENT_TARGET + "'\n" + text

    podfile.write_text(text)

for pbxproj in Path('ios').glob('**/*.pbxproj'):
    text = pbxproj.read_text()
    text = re.sub(
        r'(IPHONEOS_DEPLOYMENT_TARGET\s*=\s*)[^;]+;',
        r'\g<1>' + IOS_DEPLOYMENT_TARGET + ';',
        text,
    )
    pbxproj.write_text(text)

framework_plist = Path('ios/Flutter/AppFrameworkInfo.plist')
if framework_plist.exists():
    text = framework_plist.read_text()
    text = re.sub(
        r'(<key>MinimumOSVersion</key>\s*<string>)[^<]+(</string>)',
        r'\g<1>' + IOS_DEPLOYMENT_TARGET + r'\g<2>',
        text,
    )
    framework_plist.write_text(text)

app_delegate = Path('ios/Runner/AppDelegate.swift')
info_plist = Path('ios/Runner/Info.plist')
if info_plist.exists():
    info = plistlib.loads(info_plist.read_bytes())
    info['CFBundleDisplayName'] = APP_DISPLAY_NAME
    info['CFBundleName'] = APP_DISPLAY_NAME
    info.setdefault('NSCameraUsageDescription', '用于扫描商品条码和拍摄商品/说明书图片。')
    info.setdefault('NSPhotoLibraryUsageDescription', '用于选择商品和说明书图片。')
    info.setdefault('NSLocalNetworkUsageDescription', '用于连接你配置的局域网 NAS 服务。')
    info.setdefault('NSAppTransportSecurity', {'NSAllowsLocalNetworking': True})
    info_plist.write_bytes(plistlib.dumps(info, sort_keys=False))

if app_delegate.exists():
    text = app_delegate.read_text()
    if 'import UserNotifications' not in text:
        text = text.replace('import UIKit\n', 'import UIKit\nimport UserNotifications\n', 1)
    if 'UNUserNotificationCenter.current().delegate' not in text:
        text = text.replace(
            'GeneratedPluginRegistrant.register(with: self)\n',
            'GeneratedPluginRegistrant.register(with: self)\n    UNUserNotificationCenter.current().delegate = self\n',
            1,
        )
    app_delegate.write_text(text)
PY

# The platform shells are generated in CI, so keep the update installer bridge
# reproducible instead of relying on ignored local Android/iOS files.
python3 - <<'PY'
from pathlib import Path
import re

android_manifest = Path('android/app/src/main/AndroidManifest.xml')
if android_manifest.exists():
    text = android_manifest.read_text()
    if 'android:usesCleartextTraffic="true"' not in text:
        text, replacements = re.subn(
            r'(?m)^([ \t]*<application\b)',
            r'\1\n        android:usesCleartextTraffic="true"',
            text,
            count=1,
        )
        if replacements != 1:
            raise SystemExit('Unable to locate Android <application> for cleartext NAS access.')
    permission = '    <uses-permission android:name="android.permission.REQUEST_INSTALL_PACKAGES" />\n'
    if permission.strip() not in text:
        text = text.replace('<application', permission + '    <application', 1)
    provider = '''        <provider
            android:name="androidx.core.content.FileProvider"
            android:authorities="${applicationId}.fileprovider"
            android:exported="false"
            android:grantUriPermissions="true">
            <meta-data
                android:name="android.support.FILE_PROVIDER_PATHS"
                android:resource="@xml/file_paths" />
        </provider>
'''
    if 'androidx.core.content.FileProvider' not in text:
        text, replacements = re.subn(
            r'(?m)^[ \t]*</application>',
            provider + '    </application>',
            text,
            count=1,
        )
        if replacements != 1:
            raise SystemExit('Unable to locate Android </application> for the update provider.')
    android_manifest.write_text(text)

paths = Path('android/app/src/main/res/xml/file_paths.xml')
paths.parent.mkdir(parents=True, exist_ok=True)
paths.write_text('''<?xml version="1.0" encoding="utf-8"?>
<paths xmlns:android="http://schemas.android.com/apk/res/android">
    <files-path name="app_files" path="." />
    <cache-path name="app_cache" path="." />
    <external-files-path name="external_files" path="." />
</paths>
''')

for gradle in (Path('android/app/build.gradle'), Path('android/app/build.gradle.kts')):
    if gradle.exists():
        text = gradle.read_text()
        if 'androidx.core:core-ktx' not in text:
            marker = 'dependencies {'
            if marker in text:
                text = text.replace(marker, marker + '\n    implementation("androidx.core:core-ktx:1.15.0")', 1)
            else:
                text += '\ndependencies {\n    implementation("androidx.core:core-ktx:1.15.0")\n}\n'
            gradle.write_text(text)

main_activity = Path('android/app/src/main/kotlin/com/example/momo_box/MainActivity.kt')
if main_activity.exists():
    main_activity.write_text('''package com.example.momo_box

import android.content.ActivityNotFoundException
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.CalendarContract
import android.provider.Settings
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

class MainActivity : FlutterActivity() {
    private val channelName = "com.example.momo_box/update"
    private val localNetworkPermission = "android.permission.ACCESS_LOCAL_NETWORK"
    private val localNetworkRequestCode = 19778
    private val pendingLocalNetworkResults = mutableListOf<MethodChannel.Result>()

    private fun localNetworkStatus(): String {
        if (Build.VERSION.SDK_INT < 37 || applicationInfo.targetSdkVersion < 37) {
            return "not_required"
        }
        return if (checkSelfPermission(localNetworkPermission) == PackageManager.PERMISSION_GRANTED) {
            "granted"
        } else {
            "denied"
        }
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == localNetworkRequestCode) {
            val results = pendingLocalNetworkResults.toList()
            pendingLocalNetworkResults.clear()
            val status = localNetworkStatus()
            results.forEach { it.success(status) }
        }
    }

    override fun onDestroy() {
        val results = pendingLocalNetworkResults.toList()
        pendingLocalNetworkResults.clear()
        results.forEach { it.error("ACTIVITY_CLOSED", "权限申请页面已关闭，请重试连接。", null) }
        super.onDestroy()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.example.momo_box/calendar").setMethodCallHandler { call, result ->
            if (call.method != "addEvent") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            val title = call.argument<String>("title")
            val start = call.argument<Number>("beginTime")?.toLong()
            val end = call.argument<Number>("endTime")?.toLong()
            if (title.isNullOrBlank() || start == null || end == null || start >= end) {
                result.error("INVALID_EVENT", "日程标题或日期无效。", null)
                return@setMethodCallHandler
            }
            val intent = Intent(Intent.ACTION_INSERT, CalendarContract.Events.CONTENT_URI).apply {
                putExtra(CalendarContract.Events.TITLE, title)
                putExtra(CalendarContract.Events.DESCRIPTION, call.argument<String>("description"))
                putExtra(CalendarContract.EXTRA_EVENT_ALL_DAY, true)
                putExtra(CalendarContract.EXTRA_EVENT_BEGIN_TIME, start)
                putExtra(CalendarContract.EXTRA_EVENT_END_TIME, end)
                call.argument<String>("recurrence")?.let { putExtra(CalendarContract.Events.RRULE, it) }
            }
            try {
                startActivity(intent)
                result.success(true)
            } catch (_: ActivityNotFoundException) {
                result.success(false)
            } catch (_: SecurityException) {
                result.success(false)
            }
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.example.momo_box/local_network").setMethodCallHandler { call, result ->
            when (call.method) {
                "status" -> result.success(localNetworkStatus())
                "request" -> {
                    val status = localNetworkStatus()
                    if (status != "denied") {
                        result.success(status)
                    } else if (isFinishing || isDestroyed) {
                        result.error("ACTIVITY_CLOSED", "权限申请页面已关闭，请重试连接。", null)
                    } else {
                        pendingLocalNetworkResults.add(result)
                        if (pendingLocalNetworkResults.size == 1) {
                            try {
                                requestPermissions(arrayOf(localNetworkPermission), localNetworkRequestCode)
                            } catch (error: Exception) {
                                val results = pendingLocalNetworkResults.toList()
                                pendingLocalNetworkResults.clear()
                                results.forEach { it.error("PERMISSION_UNAVAILABLE", "无法申请局域网权限，请检查系统设置。", null) }
                            }
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName).setMethodCallHandler { call, result ->
            when (call.method) {
                "installApk" -> {
                    val path = call.argument<String>("path")
                    if (path.isNullOrBlank()) {
                        result.error("INVALID_PATH", "APK 路径为空", null)
                        return@setMethodCallHandler
                    }
                    try {
                        val apkFile = File(path)
                        if (!apkFile.exists()) {
                            result.error("FILE_NOT_FOUND", "APK 文件不存在", null)
                            return@setMethodCallHandler
                        }
                        if (!packageManager.canRequestPackageInstalls()) {
                            startActivity(Intent(
                                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                Uri.parse("package:$packageName")
                            ))
                            result.success("permission_required")
                            return@setMethodCallHandler
                        }
                        val uri = FileProvider.getUriForFile(this, "${applicationContext.packageName}.fileprovider", apkFile)
                        val intent = Intent(Intent.ACTION_VIEW).apply {
                            setDataAndType(uri, "application/vnd.android.package-archive")
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        }
                        startActivity(intent)
                        result.success("installer_opened")
                    } catch (error: Exception) {
                        result.error("INSTALL_FAILED", error.message, null)
                    }
                }
                "openUrl" -> {
                    val url = call.argument<String>("url")
                    if (url.isNullOrBlank()) {
                        result.error("INVALID_URL", "更新页面地址为空", null)
                        return@setMethodCallHandler
                    }
                    try {
                        startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)))
                        result.success(null)
                    } catch (error: Exception) {
                        result.error("OPEN_URL_FAILED", error.message, null)
                    }
                }
                else -> result.notImplemented()
            }
        }
    }
}
''')

app_delegate = Path('ios/Runner/AppDelegate.swift')
if app_delegate.exists():
    app_delegate.write_text('''import Flutter
import UIKit
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
  ) -> Bool {
    GeneratedPluginRegistrant.register(with: self)
    if let controller = window?.rootViewController as? FlutterViewController {
      let channel = FlutterMethodChannel(name: "com.example.momo_box/update", binaryMessenger: controller.binaryMessenger)
      channel.setMethodCallHandler { call, result in
        guard call.method == "openUrl",
              let args = call.arguments as? [String: Any],
              let rawUrl = args["url"] as? String,
              let url = URL(string: rawUrl) else {
          result(FlutterError(code: "INVALID_URL", message: "更新页面地址为空", details: nil))
          return
        }
        UIApplication.shared.open(url, options: [:]) { opened in
          opened ? result(nil) : result(FlutterError(code: "OPEN_URL_FAILED", message: "无法打开更新页面", details: nil))
        }
      }
    }
    UNUserNotificationCenter.current().delegate = self
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }
}
''')
PY
