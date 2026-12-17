// Pure helpers for the in-app update system (no dialogs, no downloads).
//
// Kept free of dart:io so the same logic works on Windows, Android and web
// and can be unit-tested without a device or network.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';

/// How often a running app re-checks GitHub Releases for a newer version.
const Duration updateCheckInterval = Duration(minutes: 30);

/// Attached to MaterialApp (navigatorKey / scaffoldMessengerKey) in main.dart.
/// Update dialogs are opened from above the Navigator (MaterialApp.builder),
/// so these keys provide a context that lives inside the Navigator and
/// Scaffold tree.
final GlobalKey<NavigatorState> appUpdateNavigatorKey =
    GlobalKey<NavigatorState>();
final GlobalKey<ScaffoldMessengerState> appUpdateScaffoldMessengerKey =
    GlobalKey<ScaffoldMessengerState>();

/// GitHub Releases configuration for the automatic app update check.
///
/// Defaults to the real repository so every normal build has auto-update
/// configured. Can still be overridden at build time without editing source:
///
///   flutter build apk --dart-define=UPDATE_GITHUB_OWNER=<owner> \
///                     --dart-define=UPDATE_GITHUB_REPO=<repo>
///
/// Release tags must look like `v<version>` (for example `v1.0.1`) and the
/// release must contain:
///   - Windows: an installer asset ending in `.exe`
///   - Android: an APK asset; a name containing `universal` is preferred,
///     otherwise the first `.apk` asset is used.
const String updateGithubOwner = String.fromEnvironment(
    'UPDATE_GITHUB_OWNER',
    defaultValue: 'mshafaqat073-commits');
const String updateGithubRepo = String.fromEnvironment(
    'UPDATE_GITHUB_REPO',
    defaultValue: 'smart-mobile-shop');
const String updateReleaseTagPrefix = 'v';

/// Fallback when PackageInfo is unavailable (must match pubspec.yaml version).
const String appVersionFallback = '1.0.3';

/// User-Agent sent to the GitHub API and release asset downloads.
const String updateUserAgent = 'Smart-Mobile-Shop-Updater';

/// True when [owner]/[repo] look like a real GitHub repository pair rather
/// than empty strings or placeholder values such as `OWNER_...`/`REPO_...`.
bool isUpdateRepoConfigured(String owner, String repo) {
  final o = owner.trim();
  final r = repo.trim();
  if (o.isEmpty || r.isEmpty) return false;
  if (o.startsWith('OWNER_') || r.startsWith('REPO_')) return false;
  if (o.contains('/') || r.contains('/')) return false;
  return true;
}

/// Whether this build has a GitHub repository configured for update checks.
bool get updateRepoConfigured =>
    isUpdateRepoConfigured(updateGithubOwner, updateGithubRepo);

String githubLatestReleaseUrl() =>
    'https://api.github.com/repos/${updateGithubOwner.trim()}/${updateGithubRepo.trim()}/releases/latest';

/// Runs [onTick] every [interval] (30 minutes by default) until stopped.
/// Used by both desktop/mobile and web builds.
class UpdateCheckScheduler {
  UpdateCheckScheduler({
    required this.onTick,
    this.interval = updateCheckInterval,
  });

  final void Function() onTick;
  final Duration interval;
  Timer? _timer;

  bool get running => _timer?.isActive ?? false;

  void start() {
    _timer?.cancel();
    _timer = Timer.periodic(interval, (_) => onTick());
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }
}

enum UpdatePlatform { windows, android }

enum UpdateDecision { latest, updateAvailable, noAsset }

class UpdateAsset {
  const UpdateAsset({required this.name, required this.downloadUrl, this.size});

  final String name;
  final String downloadUrl;
  final int? size;
}

class ReleaseInfo {
  const ReleaseInfo({
    required this.version,
    required this.tagName,
    required this.htmlUrl,
    required this.notes,
    required this.assets,
  });

  final String version;
  final String tagName;
  final String htmlUrl;
  final String notes;
  final List<UpdateAsset> assets;
}

/// Decides what a manual or automatic update check should do for this device.
UpdateDecision decideUpdate({
  required ReleaseInfo release,
  required String current,
  required UpdatePlatform platform,
}) {
  if (!isNewerVersion(release.version, current)) return UpdateDecision.latest;
  if (pickAsset(release.assets, platform) == null) {
    return UpdateDecision.noAsset;
  }
  return UpdateDecision.updateAvailable;
}

/// Extracts the numeric version from a tag like `v1.2.3` or `1.2.3+4`.
/// Returns null when the value is not a version.
List<int>? parseVersion(String raw) {
  var s = raw.trim();
  if (s.startsWith(updateReleaseTagPrefix)) {
    s = s.substring(updateReleaseTagPrefix.length);
  }
  final plus = s.indexOf('+');
  if (plus >= 0) s = s.substring(0, plus);
  final dash = s.indexOf('-');
  if (dash >= 0) s = s.substring(0, dash);
  final parts = s.split('.');
  if (parts.isEmpty) return null;
  final out = <int>[];
  for (final p in parts) {
    final n = int.tryParse(p);
    if (n == null || n < 0) return null;
    out.add(n);
  }
  return out;
}

/// True when [latest] is a newer version than [current].
bool isNewerVersion(String latest, String current) {
  final a = parseVersion(latest);
  final b = parseVersion(current);
  if (a == null || b == null) return false;
  final len = a.length > b.length ? a.length : b.length;
  for (var i = 0; i < len; i++) {
    final x = i < a.length ? a[i] : 0;
    final y = i < b.length ? b[i] : 0;
    if (x != y) return x > y;
  }
  return false;
}

/// Picks the right release asset for [platform]: the Windows installer
/// (`.exe`) or the Android APK (preferring a `universal` APK).
UpdateAsset? pickAsset(List<UpdateAsset> assets, UpdatePlatform platform) {
  bool ends(String name, String ext) => name.toLowerCase().endsWith(ext);
  if (platform == UpdatePlatform.windows) {
    for (final a in assets) {
      if (ends(a.name, '.exe')) return a;
    }
    return null;
  }
  UpdateAsset? anyApk;
  for (final a in assets) {
    if (!ends(a.name, '.apk')) continue;
    if (a.name.toLowerCase().contains('universal')) return a;
    anyApk ??= a;
  }
  return anyApk;
}

/// Parses the GitHub `releases/latest` JSON response.
ReleaseInfo? parseLatestRelease(Map<String, dynamic> json) {
  final tag = (json['tag_name'] ?? '').toString().trim();
  if (tag.isEmpty) return null;
  final version = parseVersion(tag);
  if (version == null) return null;
  final assets = <UpdateAsset>[];
  final rawAssets = json['assets'];
  if (rawAssets is List) {
    for (final item in rawAssets) {
      if (item is! Map) continue;
      final name = (item['name'] ?? '').toString();
      final url = (item['browser_download_url'] ?? '').toString();
      if (name.isEmpty || url.isEmpty) continue;
      final size = item['size'];
      assets.add(UpdateAsset(
        name: name,
        downloadUrl: url,
        size: size is num ? size.toInt() : null,
      ));
    }
  }
  return ReleaseInfo(
    version: version.join('.'),
    tagName: tag,
    htmlUrl: (json['html_url'] ?? '').toString(),
    notes: (json['body'] ?? '').toString().trim(),
    assets: assets,
  );
}

/// Turns a raw GitHub release body into short, plain-language notes for the
/// update dialog. Markdown/HTML formatting, images, code blocks, commit links
/// and auto-generated "Full Changelog"/contributor lines are stripped, and at
/// most [maxLines] lines are kept.
String cleanReleaseNotes(String raw, {int maxLines = 6}) {
  if (raw.trim().isEmpty) return '';
  var text = raw.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  // Drop HTML comments and fenced code blocks completely.
  text = text.replaceAll(RegExp(r'<!--[\s\S]*?-->'), '');
  text = text.replaceAll(RegExp(r'```[\s\S]*?```'), '');
  // Drop any remaining HTML tags.
  text = text.replaceAll(RegExp(r'<[^>]+>'), '');

  final lines = <String>[];
  for (final rawLine in text.split('\n')) {
    var line = rawLine.trim();
    if (line.isEmpty) continue;
    // Horizontal rules (---, ***, ___).
    if (RegExp(r'^([-*_]\s*){3,}$').hasMatch(line)) continue;

    final lower = line.toLowerCase();
    // Auto-generated GitHub footer / compare links / contributor noise.
    if (lower.contains('full changelog')) continue;
    if (lower.contains('/compare/')) continue;
    if (lower.contains('github.com/')) continue;
    if (lower.contains('made their first contribution')) continue;
    if (lower.startsWith('generated by') || lower.contains('release-please')) {
      continue;
    }

    // Images are dropped entirely; links keep only their visible label.
    line = line.replaceAll(RegExp(r'!\[[^\]]*\]\([^)]*\)'), '');
    line = line.replaceAllMapped(
        RegExp(r'\[([^\]]+)\]\([^)]*\)'), (m) => m.group(1) ?? '');
    // Markdown heading / blockquote / bullet markers.
    line = line.replaceFirst(RegExp(r'^#{1,6}\s*'), '');
    line = line.replaceFirst(RegExp(r'^>\s*'), '');
    var isBullet = false;
    if (RegExp(r'^[-*+]\s+').hasMatch(line)) {
      isBullet = true;
      line = line.replaceFirst(RegExp(r'^[-*+]\s+'), '');
    } else if (RegExp(r'^\d+[.)]\s+').hasMatch(line)) {
      isBullet = true;
    }
    // Inline markdown emphasis and inline code markers.
    line = line
        .replaceAll(RegExp(r'\*\*|__|~~|`|\*'), '')
        .replaceAll(RegExp(r'(?<!\w)_|_(?!\w)'), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (line.isEmpty) continue;
    // Bare auto-generated section headings with no useful detail.
    if (RegExp(
            r"^(what's changed|whats changed|changelog|changes|contributors|new contributors)$",
            caseSensitive: false)
        .hasMatch(line)) {
      continue;
    }
    // Lines that are only a URL are not friendly in a dialog.
    if (RegExp(r'^https?://\S+$').hasMatch(line)) continue;
    lines.add(isBullet ? '• $line' : line);
  }

  if (lines.isEmpty) return '';
  if (lines.length > maxLines) {
    return '${lines.take(maxLines).join('\n')}\n…';
  }
  return lines.join('\n');
}

/// Never throws: update checks must not disturb app startup.
Future<String> currentAppVersion() async {
  try {
    final info = await PackageInfo.fromPlatform();
    final v = info.version.trim();
    if (v.isNotEmpty) return v;
  } catch (_) {}
  return appVersionFallback;
}
