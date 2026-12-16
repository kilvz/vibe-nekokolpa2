import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:image/image.dart' as img;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zxing_lib/zxing.dart';

import '../models/activation_code.dart';

/// A pending eSIM download spotted in a notification, or a code the user
/// pasted by hand. [activationCode] is only non-null when a complete,
/// valid LPA code could be extracted; partial data (e.g. an SM-DP+
/// address with no Matching ID) is kept for display but must never be
/// turned into a QR code.
class EsimExportCandidate {
  final String sourcePackage;
  final String title;
  final String text;
  final int capturedAtMillis;
  final String? smdpAddress;
  final String? matchingId;
  final ActivationCode? activationCode;

  const EsimExportCandidate({
    required this.sourcePackage,
    required this.title,
    required this.text,
    required this.capturedAtMillis,
    this.smdpAddress,
    this.matchingId,
    this.activationCode,
  });

  bool get isComplete => activationCode != null;

  String get dedupeKey =>
      '$sourcePackage|${activationCode?.toString() ?? '$smdpAddress|$matchingId'}|$title';
}

/// Storage + extraction + QR rendering for eSIM export, plus the Android
/// bridge for notification capture and the share sheet.
class EsimExportService {
  static const MethodChannel _channel = MethodChannel(
    'ee.nekoko.esim_export',
  );

  static const String _savedCodesKey = 'esim_export_saved_codes_v1';

  // ---------------------------------------------------------------------
  // Extraction (pure, unit-tested)
  // ---------------------------------------------------------------------

  static final RegExp _lpaPattern = RegExp(r'LPA:1\$[^\s]+');
  static final RegExp _smdpPattern = RegExp(
    r'\b(?:[a-zA-Z0-9-]+\.)+(?:[a-zA-Z]{2,})\b',
  );
  static final RegExp _matchingIdLabelPattern = RegExp(
    r'(?:matching[\s_-]?id|activation[\s_-]?code)\s*[:#]?\s*([0-9A-Za-z][0-9A-Za-z\-]{3,})',
    caseSensitive: false,
  );

  /// Extract whatever activation data [title]/[text] contain. Returns a
  /// candidate even when incomplete so the UI can explain what is missing.
  static EsimExportCandidate extract({
    required String sourcePackage,
    required String title,
    required String text,
    required int capturedAtMillis,
  }) {
    final haystack = '$title\n$text';

    ActivationCode? code;
    final lpaMatch = _lpaPattern.firstMatch(haystack);
    if (lpaMatch != null) {
      var raw = lpaMatch.group(0)!;
      // Strip sentence punctuation a notification may append.
      raw = raw.replaceAll(RegExp(r'[.,;:!?\)\]]+$'), '');
      final parsed = ActivationCode.parse(raw);
      if (parsed != null &&
          ActivationCode.smdpFqdnPattern.hasMatch(parsed.smdpAddress) &&
          parsed.matchingId.isNotEmpty) {
        code = parsed;
      }
    }

    String? smdp = code?.smdpAddress;
    String? matchingId = code?.matchingId;

    if (smdp == null) {
      for (final m in _smdpPattern.allMatches(haystack)) {
        final host = m.group(0)!.toLowerCase();
        // Only hosts that look like an SM-DP+/RSP endpoint; a random
        // domain in notification text is not activation data.
        if (host.contains('smdp') ||
            host.contains('esim') ||
            host.contains('rsp') ||
            host.contains('lpa')) {
          if (ActivationCode.smdpFqdnPattern.hasMatch(host)) {
            smdp = host;
            break;
          }
        }
      }
    }

    if (matchingId == null || matchingId.isEmpty) {
      final m = _matchingIdLabelPattern.firstMatch(haystack);
      if (m != null) matchingId = m.group(1);
    }

    if (code == null &&
        smdp != null &&
        matchingId != null &&
        matchingId.isNotEmpty &&
        ActivationCode.smdpFqdnPattern.hasMatch(smdp)) {
      code = ActivationCode(
        format: 'LPA:1',
        smdpAddress: smdp,
        matchingId: matchingId,
      );
    }

    return EsimExportCandidate(
      sourcePackage: sourcePackage,
      title: title,
      text: text,
      capturedAtMillis: capturedAtMillis,
      smdpAddress: smdp,
      matchingId: (matchingId == null || matchingId.isEmpty)
          ? null
          : matchingId,
      activationCode: code,
    );
  }

  /// Parse a code the user pasted. Accepts a full LPA string, or
  /// `smdp matchingId` separated by whitespace/`$`.
  static ActivationCode? parseManual(String input) {
    final trimmed = input.trim();
    final direct = ActivationCode.parse(trimmed);
    if (direct != null &&
        ActivationCode.smdpFqdnPattern.hasMatch(direct.smdpAddress) &&
        direct.matchingId.isNotEmpty) {
      return direct;
    }
    final parts = trimmed.split(RegExp(r'[\s$]+')).where((p) => p.isNotEmpty).toList();
    if (parts.length >= 2 &&
        ActivationCode.smdpFqdnPattern.hasMatch(parts[0])) {
      return ActivationCode(
        format: 'LPA:1',
        smdpAddress: parts[0],
        matchingId: parts[1],
        smdpOid: parts.length > 2 ? parts[2] : null,
        confirmationCode: parts.length > 3 ? parts[3] : null,
      );
    }
    return null;
  }

  // ---------------------------------------------------------------------
  // Tap-to-install links + share message
  // ---------------------------------------------------------------------

  /// Apple eSIM universal link (iOS 17.4+): tapping it on an iPhone opens
  /// the system eSIM install flow with this activation code. Format per
  /// Apple's guidance: lowercase base URL, only `carddata` customized,
  /// carrying the raw GSMA LPA string.
  static String appleInstallLink(ActivationCode code) =>
      'https://esimsetup.apple.com/esim_qrcode_provisioning'
      '?carddata=${code.toString()}';

  /// Android equivalent (Android 10+, current GMS/SIM Manager): tapping
  /// it opens the system eSIM installer. Known limit: opening it from
  /// WhatsApp is not supported; Chrome/Gmail/SMS work.
  static String androidInstallLink(ActivationCode code) =>
      'https://esimsetup.android.com/esim_qrcode_provisioning'
      '?carddata=${code.toString()}';

  /// Text shared alongside the QR image: tap-to-install links for iPhone
  /// and Android, plus the raw LPA code for manual paste/scan anywhere.
  static String shareMessage(ActivationCode code) {
    return 'Install this eSIM:\n'
        'iPhone (iOS 17.4+): ${appleInstallLink(code)}\n'
        'Android (10+): ${androidInstallLink(code)}\n'
        'Or scan the QR image / paste this code in eSIM settings:\n'
        '${code.toString()}';
  }

  // ---------------------------------------------------------------------
  // QR rendering
  // ---------------------------------------------------------------------

  /// Render [code] as a PNG QR image other phones can scan.
  static Uint8List qrPng(ActivationCode code, {int size = 720}) {
    final matrix = MultiFormatWriter().encode(
      code.toString(),
      BarcodeFormat.qrCode,
      size,
      size,
    );
    final image = img.Image(width: matrix.width, height: matrix.height);
    for (var y = 0; y < matrix.height; y++) {
      for (var x = 0; x < matrix.width; x++) {
        if (matrix.get(x, y)) {
          image.setPixelRgb(x, y, 0, 0, 0);
        } else {
          image.setPixelRgb(x, y, 255, 255, 255);
        }
      }
    }
    return Uint8List.fromList(img.encodePng(image));
  }

  // ---------------------------------------------------------------------
  // Saved activation codes (recorded at successful download time)
  // ---------------------------------------------------------------------

  static String _normalizeIccid(String iccid) =>
      iccid.replaceAll(RegExp(r'[^0-9]'), '');

  Future<void> saveActivationCode(String iccid, ActivationCode code) async {
    final prefs = await SharedPreferences.getInstance();
    final map = _readSavedCodes(prefs);
    map[_normalizeIccid(iccid)] = code.toString();
    await prefs.setString(_savedCodesKey, jsonEncode(map));
  }

  Future<ActivationCode?> savedActivationCode(String iccid) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = _readSavedCodes(prefs)[_normalizeIccid(iccid)];
    return raw == null ? null : ActivationCode.parse(raw);
  }

  Map<String, String> _readSavedCodes(SharedPreferences prefs) {
    final raw = prefs.getString(_savedCodesKey);
    if (raw == null || raw.isEmpty) return {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return decoded.map((k, v) => MapEntry(k.toString(), v.toString()));
      }
    } catch (_) {}
    return {};
  }

  // ---------------------------------------------------------------------
  // Android bridge: notification capture + share sheet
  // ---------------------------------------------------------------------

  bool get isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  Future<bool> isNotificationAccessGranted() async {
    if (!isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>(
            'isNotificationAccessGranted',
          ) ??
          false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<void> openNotificationAccessSettings() async {
    if (!isAndroid) return;
    try {
      await _channel.invokeMethod<void>('openNotificationAccessSettings');
    } on MissingPluginException {
      // Non-Android build; the UI explains capture is Android-only.
    }
  }

  /// Captured pending-download notifications, newest first, deduplicated.
  Future<List<EsimExportCandidate>> capturedCandidates() async {
    if (!isAndroid) return const [];
    List<dynamic>? raw;
    try {
      raw = await _channel.invokeMethod<List<dynamic>>('getCaptures');
    } on MissingPluginException {
      return const [];
    }
    if (raw == null) return const [];
    final seen = <String>{};
    final out = <EsimExportCandidate>[];
    for (final entry in raw) {
      if (entry is! Map) continue;
      final candidate = extract(
        sourcePackage: (entry['package'] ?? '').toString(),
        title: (entry['title'] ?? '').toString(),
        text: (entry['text'] ?? '').toString(),
        capturedAtMillis: (entry['time'] as num?)?.toInt() ?? 0,
      );
      if (seen.add(candidate.dedupeKey)) out.add(candidate);
    }
    out.sort((a, b) => b.capturedAtMillis.compareTo(a.capturedAtMillis));
    return out;
  }

  Future<void> clearCaptures() async {
    if (!isAndroid) return;
    try {
      await _channel.invokeMethod<void>('clearCaptures');
    } on MissingPluginException {
      // Nothing captured on this platform.
    }
  }

  /// Share the LPA code as text via the Android share sheet.
  /// Returns false when sharing is unavailable on this platform.
  Future<bool> shareText(String text, {String? subject}) async {
    if (!isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('shareText', {
            'text': text,
            'subject': subject,
          }) ??
          false;
    } on MissingPluginException {
      return false;
    }
  }

  /// Send the QR image + install links straight to WhatsApp.
  /// Returns false when WhatsApp is not installed / unavailable.
  Future<bool> shareToWhatsApp(
    Uint8List png,
    String fileName,
    String text,
  ) async {
    if (!isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('shareToWhatsApp', {
            'bytes': png,
            'fileName': fileName,
            'text': text,
          }) ??
          false;
    } on MissingPluginException {
      return false;
    }
  }

  /// Share a PNG (the QR image) via the Android share sheet.
  Future<bool> sharePng(Uint8List png, String fileName) async {
    if (!isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('sharePng', {
            'bytes': png,
            'fileName': fileName,
          }) ??
          false;
    } on MissingPluginException {
      return false;
    }
  }
}
