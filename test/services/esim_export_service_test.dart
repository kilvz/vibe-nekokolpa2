import 'package:flutter_test/flutter_test.dart';
import 'package:nlpa2/models/activation_code.dart';
import 'package:nlpa2/services/esim_export_service.dart';

void main() {
  group('EsimExportService.extract', () {
    test('extracts a complete LPA code from notification text', () {
      final candidate = EsimExportService.extract(
        sourcePackage: 'com.example.carrier',
        title: 'Download your eSIM',
        text: 'Tap to install LPA:1\$smdp.example.com\$ABC-123.',
        capturedAtMillis: 1,
      );
      expect(candidate.isComplete, isTrue);
      expect(candidate.activationCode!.smdpAddress, 'smdp.example.com');
      expect(candidate.activationCode!.matchingId, 'ABC-123');
    });

    test('SM-DP+ without Matching ID stays incomplete (no QR)', () {
      final candidate = EsimExportService.extract(
        sourcePackage: 'com.google.android.apps.tycho',
        title: 'Download your eSIM',
        text: 'Install now from smdp.example.com',
        capturedAtMillis: 1,
      );
      expect(candidate.isComplete, isFalse);
      expect(candidate.smdpAddress, 'smdp.example.com');
      expect(candidate.matchingId, isNull);
    });

    test('labelled Matching ID plus SM-DP+ host completes the code', () {
      final candidate = EsimExportService.extract(
        sourcePackage: 'com.example.carrier',
        title: 'eSIM ready',
        text: 'Server rsp.example.com, Matching ID: XYZ-789',
        capturedAtMillis: 1,
      );
      expect(candidate.isComplete, isTrue);
      expect(
        candidate.activationCode.toString(),
        'LPA:1\$rsp.example.com\$XYZ-789',
      );
    });

    test('unrelated domains are not treated as SM-DP+', () {
      final candidate = EsimExportService.extract(
        sourcePackage: 'com.example.carrier',
        title: 'Download eSIM',
        text: 'See www.google.com for help',
        capturedAtMillis: 1,
      );
      expect(candidate.isComplete, isFalse);
      expect(candidate.smdpAddress, isNull);
    });
  });

  group('EsimExportService.parseManual', () {
    test('parses full LPA string', () {
      final code = EsimExportService.parseManual(
        'LPA:1\$smdp.example.com\$ABC-123',
      );
      expect(code?.matchingId, 'ABC-123');
    });

    test('rejects partial input', () {
      expect(EsimExportService.parseManual('smdp.example.com'), isNull);
      expect(EsimExportService.parseManual('hello world'), isNull);
    });
  });

  group('install links', () {
    final code = ActivationCode(
      format: 'LPA:1',
      smdpAddress: 'smdp.example.com',
      matchingId: 'ABC-123',
    );

    test('Apple universal link carries raw carddata', () {
      expect(
        EsimExportService.appleInstallLink(code),
        'https://esimsetup.apple.com/esim_qrcode_provisioning'
        '?carddata=LPA:1\$smdp.example.com\$ABC-123',
      );
    });

    test('Android link and share message contain both links + raw code', () {
      expect(
        EsimExportService.androidInstallLink(code),
        startsWith('https://esimsetup.android.com/'),
      );
      final message = EsimExportService.shareMessage(code);
      expect(message, contains('esimsetup.apple.com'));
      expect(message, contains('esimsetup.android.com'));
      expect(message, contains('LPA:1\$smdp.example.com\$ABC-123'));
    });
  });

  test('qrPng renders a PNG', () {
    final png = EsimExportService.qrPng(
      ActivationCode(
        format: 'LPA:1',
        smdpAddress: 'smdp.example.com',
        matchingId: 'ABC-123',
      ),
      size: 200,
    );
    // PNG magic bytes.
    expect(png.sublist(0, 4), [0x89, 0x50, 0x4E, 0x47]);
  });
}
