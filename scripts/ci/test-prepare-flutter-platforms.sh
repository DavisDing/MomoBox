#!/usr/bin/env bash
# Dependency-free regression test for the CI platform preparation script.
set -euo pipefail

readonly script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly temporary_root="$(mktemp -d)"
trap 'rm -rf "$temporary_root"' EXIT

# Keep the single chained GitHub workflow aligned with the platform baseline.
readonly workflow="$script_dir/../../.github/workflows/pipeline.yml"

grep -q 'platforms;android-37.0' "$workflow"
if grep -q 'platforms;android-37"' "$workflow"; then
  printf 'FAIL: stale Android SDK package reference in %s\n' "$workflow" >&2
  exit 1
fi

grep -q '^    runs-on: xcode-27$' "$workflow"
if grep -q '^    runs-on: macos-latest$' "$workflow"; then
  printf 'FAIL: iOS CI must use the Xcode 27 runner\n' >&2
  exit 1
fi

flutter_pin_count="$(grep -c 'flutter-version: 3\.47\.9' "$workflow")"
if [[ "$flutter_pin_count" -ne 3 ]]; then
  printf 'FAIL: all three Flutter jobs must use the tested 3.47.9 SDK pin (found %s)\n' "$flutter_pin_count" >&2
  exit 1
fi
if grep -q 'channel: stable' "$workflow"; then
  printf 'FAIL: floating Flutter stable channel makes analyzer/release behavior nondeterministic\n' >&2
  exit 1
fi
grep -Fq "if: always() && steps.ui_capture.outcome == 'success'" "$workflow"

grep -q '^    needs: \[prepare, flutter-verify, ios-verify, backend-verify\]$' "$workflow"
grep -q '^    needs: \[prepare, build-release-packages\]$' "$workflow"

for obsolete_workflow in flutter-ci.yml release.yml backend-image.yml; do
  if [[ -e "$script_dir/../../.github/workflows/$obsolete_workflow" ]]; then
    printf 'FAIL: obsolete standalone workflow still exists: %s\n' "$obsolete_workflow" >&2
    exit 1
  fi
done

mkdir -p "$temporary_root/bin" "$temporary_root/project"
cat > "$temporary_root/bin/flutter" <<'FLUTTER'
#!/usr/bin/env bash
set -euo pipefail
mkdir -p android/app/src/main/res/values android/app/src/main/kotlin/com/example/momo_box \
  ios/Runner ios/Flutter ios/Runner.xcodeproj test
cat > test/widget_test.dart <<'DART'
void main() {
  MyApp();
}
DART
cat > android/app/src/main/kotlin/com/example/momo_box/MainActivity.kt <<'KOTLIN'
package com.example.momo_box

class MainActivity
KOTLIN
cat > android/app/src/main/AndroidManifest.xml <<'XML'
<manifest xmlns:android="http://schemas.android.com/apk/res/android">
    <application
        android:label="momo_box"
        android:icon="@mipmap/ic_launcher">
    </application>
</manifest>
XML
cat > android/gradle.properties <<'PROP'
org.gradle.jvmargs=-Xmx4G
android.useAndroidX=true
PROP
cat > android/build.gradle <<'ROOTGRADLE'
allprojects { repositories { google() } }
ROOTGRADLE
cat > android/build.gradle.kts <<'ROOTKTS'
allprojects { repositories { google() } }
ROOTKTS
cat > android/app/build.gradle <<'GRADLE'
plugins { id 'com.android.application' }

android {
    compileSdk = flutter.compileSdkVersion

    defaultConfig {
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
    }

    compileOptions {
        sourceCompatibility JavaVersion.VERSION_1_8
        targetCompatibility JavaVersion.VERSION_1_8
    }

    buildTypes {
        release {
            signingConfig signingConfigs.debug
        }
    }
}

dependencies {
}
GRADLE
cat > android/app/build.gradle.kts <<'KTS'
plugins { id("com.android.application") }

android {
    compileSdk = flutter.compileSdkVersion

    defaultConfig {
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_1_8
        targetCompatibility = JavaVersion.VERSION_1_8
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.getByName("debug")
        }
    }
}
KTS
cat > ios/Runner/Info.plist <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
  <dict>
    <key>CFBundleDisplayName</key><string>Momo Box</string>
    <key>CFBundleName</key><string>momo_box</string>
    <key>CFBundleIdentifier</key><string>$(PRODUCT_BUNDLE_IDENTIFIER)</string>
  </dict>
</plist>
PLIST
cat > ios/Runner/AppDelegate.swift <<'SWIFT'
import UIKit
import Flutter

@main
@objc class AppDelegate: FlutterAppDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    GeneratedPluginRegistrant.register(with: self)
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }
}
SWIFT
cat > ios/Podfile <<'POD'
platform :ios, '12.0'
POD
cat > ios/Runner.xcodeproj/project.pbxproj <<'PBX'
IPHONEOS_DEPLOYMENT_TARGET = 12.0;
PBX
cat > ios/Flutter/AppFrameworkInfo.plist <<'PLIST'
<key>MinimumOSVersion</key>
<string>12.0</string>
PLIST
FLUTTER
chmod +x "$temporary_root/bin/flutter"

cp "$script_dir/prepare-flutter-platforms.sh" "$temporary_root/project/prepare.sh"
cp "$script_dir/android-notification-rules.pro" "$temporary_root/project/android-notification-rules.pro"
cp -R "$script_dir/mobile-icons" "$temporary_root/project/mobile-icons"
(
  cd "$temporary_root/project"
  PATH="$temporary_root/bin:$PATH" bash ./prepare.sh
  printf '\n-keep class example.ExistingRule { *; }\n' >> android/app/proguard-rules.pro
  PATH="$temporary_root/bin:$PATH" bash ./prepare.sh

  test ! -e test/widget_test.dart
  python3 - <<'PY'
from pathlib import Path
import plistlib
import xml.etree.ElementTree as ET

application = ET.parse('android/app/src/main/AndroidManifest.xml').find('application')
android = '{http://schemas.android.com/apk/res/android}'
assert application.get(android + 'label') == 'MoMo_Box'
assert application.get(android + 'icon') == '@mipmap/ic_launcher'
info = plistlib.loads(Path('ios/Runner/Info.plist').read_bytes())
assert info['CFBundleDisplayName'] == info['CFBundleName'] == 'MoMo_Box'
assert info['CFBundleIdentifier'] == '$(PRODUCT_BUNDLE_IDENTIFIER)'

for source, generated in (
    ('android-res', 'android/app/src/main/res'),
    ('ios-appiconset', 'ios/Runner/Assets.xcassets/AppIcon.appiconset'),
):
    source = Path('mobile-icons', source)
    icons = list(source.rglob('*.png'))
    assert icons, f'No launcher icons in {source}'
    for icon in icons:
        installed = Path(generated, icon.relative_to(source))
        assert installed.read_bytes() == icon.read_bytes(), installed
PY
  for permission in INTERNET ACCESS_LOCAL_NETWORK; do
    test "$(grep -c "android.permission.$permission\"" android/app/src/main/AndroidManifest.xml)" -eq 1
  done
  activity=android/app/src/main/kotlin/com/example/momo_box/MainActivity.kt
  grep -q 'com.example.momo_box/local_network' "$activity"
  grep -q 'Build.VERSION.SDK_INT < 37' "$activity"
  grep -q 'applicationInfo.targetSdkVersion < 37' "$activity"
  grep -q 'checkSelfPermission(localNetworkPermission)' "$activity"
  grep -q 'requestPermissions(arrayOf(localNetworkPermission), localNetworkRequestCode)' "$activity"
  grep -q 'super.onRequestPermissionsResult(requestCode, permissions, grantResults)' "$activity"
  grep -q 'pendingLocalNetworkResults.clear()' "$activity"
  grep -q '"installApk" ->' "$activity"
  grep -q 'android.permission.POST_NOTIFICATIONS' android/app/src/main/AndroidManifest.xml
  grep -q 'android.permission.RECEIVE_BOOT_COMPLETED' android/app/src/main/AndroidManifest.xml
  grep -q 'android.permission.CAMERA' android/app/src/main/AndroidManifest.xml
  grep -q 'android:usesCleartextTraffic="true"' android/app/src/main/AndroidManifest.xml
  test "$(grep -c 'POST_NOTIFICATIONS' android/app/src/main/AndroidManifest.xml)" -eq 1
  test "$(grep -c 'android.permission.CAMERA' android/app/src/main/AndroidManifest.xml)" -eq 1
  test "$(grep -c 'ScheduledNotificationReceiver' android/app/src/main/AndroidManifest.xml)" -eq 1
  test "$(grep -c 'ScheduledNotificationBootReceiver' android/app/src/main/AndroidManifest.xml)" -eq 1
  grep -q 'android.permission.REQUEST_INSTALL_PACKAGES' android/app/src/main/AndroidManifest.xml
  test "$(grep -c 'android.permission.REQUEST_INSTALL_PACKAGES' android/app/src/main/AndroidManifest.xml)" -eq 1
  grep -q 'androidx.core.content.FileProvider' android/app/src/main/AndroidManifest.xml
  test -f android/app/src/main/res/xml/file_paths.xml
  grep -q 'external-files-path' android/app/src/main/res/xml/file_paths.xml
  grep -q 'androidx.core:core-ktx:1.15.0' android/app/build.gradle
  grep -q 'androidx.core:core-ktx:1.15.0' android/app/build.gradle.kts
  grep -q 'com.example.momo_box/update' android/app/src/main/kotlin/com/example/momo_box/MainActivity.kt
  grep -q 'installApk' android/app/src/main/kotlin/com/example/momo_box/MainActivity.kt
  grep -q 'canRequestPackageInstalls' android/app/src/main/kotlin/com/example/momo_box/MainActivity.kt
  grep -q 'ACTION_MANAGE_UNKNOWN_APP_SOURCES' android/app/src/main/kotlin/com/example/momo_box/MainActivity.kt
  grep -q 'permission_required' android/app/src/main/kotlin/com/example/momo_box/MainActivity.kt
  grep -q 'installer_opened' android/app/src/main/kotlin/com/example/momo_box/MainActivity.kt
  python3 - <<'PY'
import xml.etree.ElementTree as ET

paths = ET.parse('android/app/src/main/res/xml/file_paths.xml').getroot()
# getTemporaryDirectory() writes under cacheDir; sharing must cover updates/.
assert any(p.tag == 'cache-path' and p.attrib.get('path') in ('.', 'updates/')
           for p in paths), 'APK cache directory is not shared with the installer'
assert not any(p.tag == 'root-path' for p in paths), 'Do not expose the filesystem root'
PY
  grep -q 'openUrl' android/app/src/main/kotlin/com/example/momo_box/MainActivity.kt
  grep -q 'com.example.momo_box/calendar' "$activity"
  grep -q 'Intent.ACTION_INSERT, CalendarContract.Events.CONTENT_URI' "$activity"
  grep -q 'CalendarContract.EXTRA_EVENT_ALL_DAY, true' "$activity"
  grep -q 'CalendarContract.Events.RRULE' "$activity"
  ! grep -Eq 'android.permission.(READ|WRITE)_CALENDAR' android/app/src/main/AndroidManifest.xml
  grep -q 'compileSdk = 37' android/app/build.gradle
  grep -q 'minSdk = 36' android/app/build.gradle
  grep -q 'targetSdk = 37' android/app/build.gradle
  grep -q 'compileSdk = 37' android/app/build.gradle.kts
  grep -q 'minSdk = 36' android/app/build.gradle.kts
  grep -q 'targetSdk = 37' android/app/build.gradle.kts
  grep -q 'isCoreLibraryDesugaringEnabled = true' android/app/build.gradle.kts
  grep -q 'kotlin.jvm.target.validation.mode=warning' android/gradle.properties
  grep -q 'jvmTarget' android/build.gradle
  grep -q 'jvmTarget' android/build.gradle.kts
  grep -q 'coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.0.3")' android/app/build.gradle.kts
  grep -q 'coreLibraryDesugaringEnabled true' android/app/build.gradle
  test "$(grep -c 'desugar_jdk_libs' android/app/build.gradle)" -eq 1
  test "$(grep -c 'desugar_jdk_libs' android/app/build.gradle.kts)" -eq 1
  grep -q 'tools:keep="@mipmap/ic_launcher"' android/app/src/main/res/values/keep.xml
  grep -q 'proguardFiles' android/app/build.gradle
  grep -q 'proguardFiles' android/app/build.gradle.kts
  grep -Fq -- '-keepattributes Signature,InnerClasses,EnclosingMethod,*Annotation*' android/app/proguard-rules.pro
  grep -Fq -- '-keep class com.google.gson.reflect.TypeToken { *; }' android/app/proguard-rules.pro
  grep -Fq -- '-keep class * extends com.google.gson.reflect.TypeToken { *; }' android/app/proguard-rules.pro
  grep -Fq -- '-keep class com.dexterous.flutterlocalnotifications.models.** { *; }' android/app/proguard-rules.pro
  grep -Fq -- '-keep class example.ExistingRule { *; }' android/app/proguard-rules.pro
  test "$(grep -c '^# BEGIN MomoBox notification serialization$' android/app/proguard-rules.pro)" -eq 1
  test "$(grep -c '^# END MomoBox notification serialization$' android/app/proguard-rules.pro)" -eq 1
  grep -q 'compileSdk' android/build.gradle
  grep -q 'compileSdk' android/build.gradle.kts
  grep -q 'import UserNotifications' ios/Runner/AppDelegate.swift
  grep -q 'UNUserNotificationCenter.current().delegate = self' ios/Runner/AppDelegate.swift
  grep -q "platform :ios, '27.0'" ios/Podfile
  grep -q 'IPHONEOS_DEPLOYMENT_TARGET = 27.0;' ios/Runner.xcodeproj/project.pbxproj
  grep -q '<string>27.0</string>' ios/Flutter/AppFrameworkInfo.plist
  grep -q 'NSCameraUsageDescription' ios/Runner/Info.plist
  grep -q 'NSPhotoLibraryUsageDescription' ios/Runner/Info.plist
  grep -q 'NSLocalNetworkUsageDescription' ios/Runner/Info.plist
  grep -q 'NSAllowsLocalNetworking' ios/Runner/Info.plist
  test "$(grep -c 'NSCameraUsageDescription' ios/Runner/Info.plist)" -eq 1
  test "$(grep -c 'NSPhotoLibraryUsageDescription' ios/Runner/Info.plist)" -eq 1
)

printf 'PASS: platform preparation regression tests\n'
