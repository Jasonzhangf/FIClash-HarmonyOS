import 'dart:io';

import 'package:fl_clash/common/constant.dart';
import 'package:fl_clash/common/system.dart';
import 'package:package_info_plus/package_info_plus.dart';

const _ohosAppVersion = '0.9.6';
const _ohosAppBuildNumber = '2026121801';

String _ohosBuildValue(String appValue, String flutterValue, String fallback) {
  if (appValue.isNotEmpty) {
    return appValue;
  }
  if (flutterValue.isNotEmpty) {
    return flutterValue;
  }
  return fallback;
}

/// package_info_plus has no OHOS implementation, so the OHOS build carries its
/// version as compile-time values instead of a platform channel.
Future<PackageInfo> readPackageInfo() async {
  if (!system.isOhos) {
    return PackageInfo.fromPlatform();
  }
  return PackageInfo(
    appName: appName,
    packageName: packageName,
    version: _ohosBuildValue(
      const String.fromEnvironment('APP_VERSION'),
      const String.fromEnvironment('FLUTTER_BUILD_NAME'),
      _ohosAppVersion,
    ),
    buildNumber: _ohosBuildValue(
      const String.fromEnvironment('APP_BUILD_NUMBER'),
      const String.fromEnvironment('FLUTTER_BUILD_NUMBER'),
      _ohosAppBuildNumber,
    ),
  );
}

extension PackageInfoExtension on PackageInfo {
  String get ua => [
    '$appName/v$version',
    'clash-verge',
    'Platform/${Platform.operatingSystem}',
  ].join(' ');
}

const releaseNotesBeginMarker = '<!-- flclash:changelog:begin -->';
const releaseNotesEndMarker = '<!-- flclash:changelog:end -->';

List<String> parseReleaseBody(String? body) {
  if (body == null) return [];
  final regex = RegExp(r'^[ \t]*-[ \t]+(.*)$', multiLine: true);
  return regex
      .allMatches(scopeReleaseNotes(body))
      .map((match) => match.group(1)?.trim() ?? '')
      .where((item) => item.isNotEmpty)
      .toList();
}

String scopeReleaseNotes(String body) {
  final begin = body.indexOf(releaseNotesBeginMarker);
  if (begin < 0) return body;
  final start = begin + releaseNotesBeginMarker.length;
  final end = body.indexOf(releaseNotesEndMarker, start);
  return end < 0 ? body.substring(start) : body.substring(start, end);
}
