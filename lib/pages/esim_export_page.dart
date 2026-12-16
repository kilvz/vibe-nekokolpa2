import 'dart:io' as io;
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/activation_code.dart';
import '../services/esim_export_service.dart';

/// Export / share an eSIM activation code so another phone can install it:
/// as a scannable QR image, a copyable LPA string, a saved .txt/.png file,
/// or through the Android share sheet.
///
/// Sources, in order: the code saved when this profile was downloaded,
/// pending-download notifications captured on Android, or a code pasted
/// by hand. A QR is only ever generated from a complete LPA code.
class EsimExportPage extends StatefulWidget {
  /// ICCID of the profile being exported, when opened from a profile.
  final String? iccid;

  /// Display name of that profile, for titles/file names.
  final String? profileName;

  /// SM-DP+ address stored on the installed profile, if known. Shown as a
  /// hint for the manual-paste path; it is not enough to build a QR alone.
  final String? knownSmdpAddress;

  const EsimExportPage({
    super.key,
    this.iccid,
    this.profileName,
    this.knownSmdpAddress,
  });

  @override
  State<EsimExportPage> createState() => _EsimExportPageState();
}

class _EsimExportPageState extends State<EsimExportPage> {
  final _service = EsimExportService();
  final _pasteController = TextEditingController();

  ActivationCode? _savedCode;
  ActivationCode? _selectedCode;
  List<EsimExportCandidate> _candidates = const [];
  bool _notificationAccess = false;
  bool _loading = true;
  Uint8List? _qrPng;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _pasteController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    ActivationCode? saved;
    if (widget.iccid != null) {
      saved = await _service.savedActivationCode(widget.iccid!);
    }
    final access = await _service.isNotificationAccessGranted();
    final candidates = await _service.capturedCandidates();
    if (!mounted) return;
    setState(() {
      _savedCode = saved;
      _notificationAccess = access;
      _candidates = candidates;
      _loading = false;
      if (saved != null) {
        _selectedCode = saved;
        _qrPng = EsimExportService.qrPng(saved);
      }
    });
  }

  void _select(ActivationCode code) {
    setState(() {
      _selectedCode = code;
      _qrPng = EsimExportService.qrPng(code);
    });
  }

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  String get _fileBase {
    final name = (widget.profileName ?? 'esim')
        .replaceAll(RegExp(r'[^A-Za-z0-9_-]+'), '_')
        .trim();
    return name.isEmpty ? 'esim' : name;
  }

  Future<void> _saveTxt() async {
    final code = _selectedCode;
    if (code == null || kIsWeb) return;
    final path = await FilePicker.platform.saveFile(
      dialogTitle: 'Save eSIM activation code',
      fileName: '$_fileBase-activation-code.txt',
      type: FileType.custom,
      allowedExtensions: ['txt'],
    );
    if (path == null) return;
    await io.File(
      path,
    ).writeAsString('${EsimExportService.shareMessage(code)}\n');
    _snack('Saved activation code to file');
  }

  Future<void> _savePng() async {
    final png = _qrPng;
    if (png == null || kIsWeb) return;
    final path = await FilePicker.platform.saveFile(
      dialogTitle: 'Save eSIM QR code',
      fileName: '$_fileBase-qr.png',
      type: FileType.custom,
      allowedExtensions: ['png'],
    );
    if (path == null) return;
    await io.File(path).writeAsBytes(png);
    _snack('Saved QR image to file');
  }

  Future<void> _shareText() async {
    final code = _selectedCode;
    if (code == null) return;
    final message = EsimExportService.shareMessage(code);
    final ok = await _service.shareText(
      message,
      subject: 'eSIM activation code',
    );
    if (!ok) {
      await Clipboard.setData(ClipboardData(text: message));
      _snack('Share sheet unavailable here; install links copied instead');
    }
  }

  Future<void> _sharePng() async {
    final png = _qrPng;
    if (png == null) return;
    final ok = await _service.sharePng(png, '$_fileBase-qr.png');
    if (!ok) _snack('Share sheet unavailable here; use Save QR image');
  }

  Future<void> _shareWhatsApp() async {
    final code = _selectedCode;
    final png = _qrPng;
    if (code == null || png == null) return;
    final ok = await _service.shareToWhatsApp(
      png,
      '$_fileBase-qr.png',
      EsimExportService.shareMessage(code),
    );
    if (!ok) {
      _snack('WhatsApp not available here; use Share QR image instead');
    }
  }

  void _usePasted() {
    final code = EsimExportService.parseManual(_pasteController.text);
    if (code == null) {
      _snack(
        'Not a complete activation code. Paste the full '
        'LPA:1\$SM-DP+\$Matching-ID string.',
      );
      return;
    }
    _select(code);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.profileName == null
              ? 'Export / share eSIM'
              : 'Export ${widget.profileName}',
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: 'Refresh captured notifications',
            onPressed: _load,
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Text(
                  'Send this eSIM to another phone as a QR code or LPA '
                  'activation code. The other phone scans the QR (or pastes '
                  'the code) in its eSIM settings / LPA app to install. '
                  'The carrier may still refuse the code on another device.',
                  style: theme.textTheme.bodyMedium,
                ),
                const SizedBox(height: 16),
                if (widget.iccid != null) ...[
                  _sectionTitle('This profile'),
                  if (_savedCode != null)
                    ListTile(
                      leading: const Icon(Icons.sim_card_outlined),
                      title: Text(_savedCode!.smdpAddress),
                      subtitle: const Text(
                        'Activation code saved when this profile was '
                        'downloaded in this app.',
                      ),
                      trailing: const Icon(Icons.qr_code_2),
                      onTap: () => _select(_savedCode!),
                    )
                  else
                    ListTile(
                      leading: const Icon(Icons.info_outline),
                      title: const Text('No saved activation code'),
                      subtitle: Text(
                        'Installed profiles do not keep their Matching ID, '
                        'and this profile was not downloaded in this app '
                        'after export support was added, so there is '
                        'nothing to export automatically.'
                        '${widget.knownSmdpAddress != null ? ' Its SM-DP+ is ${widget.knownSmdpAddress}; paste the full code below if the carrier gave you one.' : ' Paste the full code below if the carrier gave you one.'}',
                      ),
                    ),
                  const SizedBox(height: 16),
                ],
                _sectionTitle('Pending downloads from notifications'),
                if (!_service.isAndroid)
                  const ListTile(
                    leading: Icon(Icons.info_outline),
                    title: Text('Notification capture is Android-only'),
                    subtitle: Text(
                      'On this platform, paste the activation code below.',
                    ),
                  )
                else if (!_notificationAccess)
                  ListTile(
                    leading: const Icon(Icons.notifications_off_outlined),
                    title: const Text('Notification access not granted'),
                    subtitle: const Text(
                      'Grant notification access so a carrier "download / '
                      'install eSIM" notification can be captured here '
                      'instead of only offering Install. Capture only '
                      'reads eSIM-related notifications and stays on this '
                      'device.',
                    ),
                    trailing: FilledButton(
                      onPressed: () async {
                        await _service.openNotificationAccessSettings();
                      },
                      child: const Text('Grant'),
                    ),
                  )
                else if (_candidates.isEmpty)
                  const ListTile(
                    leading: Icon(Icons.notifications_none_outlined),
                    title: Text('No pending eSIM download captured yet'),
                    subtitle: Text(
                      'When the carrier posts a download/install eSIM '
                      'notification, it will appear here. Tap refresh '
                      'after it arrives.',
                    ),
                  )
                else
                  ..._candidates.map(_candidateTile),
                const SizedBox(height: 16),
                _sectionTitle('Paste activation code'),
                TextField(
                  controller: _pasteController,
                  decoration: const InputDecoration(
                    labelText: 'LPA:1\$SM-DP+\$Matching-ID',
                    hintText: 'Paste the code the carrier gave you',
                    border: OutlineInputBorder(),
                  ),
                  minLines: 1,
                  maxLines: 3,
                ),
                const SizedBox(height: 8),
                Align(
                  alignment: Alignment.centerRight,
                  child: FilledButton.icon(
                    onPressed: _usePasted,
                    icon: const Icon(Icons.qr_code_2),
                    label: const Text('Create QR from pasted code'),
                  ),
                ),
                if (_selectedCode != null) ...[
                  const SizedBox(height: 24),
                  _sectionTitle('QR code for the other phone'),
                  Center(
                    child: Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Image.memory(_qrPng!, width: 260, height: 260),
                    ),
                  ),
                  const SizedBox(height: 12),
                  SelectableText(
                    _selectedCode.toString(),
                    style: const TextStyle(fontFamily: 'monospace'),
                  ),
                  const SizedBox(height: 8),
                  SelectableText(
                    'iPhone tap-to-install (iOS 17.4+):\n'
                    '${EsimExportService.appleInstallLink(_selectedCode!)}',
                  ),
                  const SizedBox(height: 8),
                  SelectableText(
                    'Android tap-to-install (10+; open from Chrome/Gmail, '
                    'not WhatsApp):\n'
                    '${EsimExportService.androidInstallLink(_selectedCode!)}',
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      FilledButton.icon(
                        onPressed: _shareWhatsApp,
                        icon: const Icon(Icons.chat_outlined),
                        label: const Text('Send via WhatsApp'),
                      ),
                      FilledButton.icon(
                        onPressed: _sharePng,
                        icon: const Icon(Icons.share_outlined),
                        label: const Text('Share QR image'),
                      ),
                      OutlinedButton.icon(
                        onPressed: _shareText,
                        icon: const Icon(Icons.ios_share_outlined),
                        label: const Text('Share LPA code'),
                      ),
                      OutlinedButton.icon(
                        onPressed: () async {
                          await Clipboard.setData(
                            ClipboardData(text: _selectedCode.toString()),
                          );
                          _snack('LPA code copied');
                        },
                        icon: const Icon(Icons.copy_outlined),
                        label: const Text('Copy LPA code'),
                      ),
                      OutlinedButton.icon(
                        onPressed: _savePng,
                        icon: const Icon(Icons.image_outlined),
                        label: const Text('Save QR image'),
                      ),
                      OutlinedButton.icon(
                        onPressed: _saveTxt,
                        icon: const Icon(Icons.save_outlined),
                        label: const Text('Save code to file'),
                      ),
                    ],
                  ),
                ],
              ],
            ),
    );
  }

  Widget _sectionTitle(String text) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Text(
        text,
        style: Theme.of(
          context,
        ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
      ),
    );
  }

  Widget _candidateTile(EsimExportCandidate candidate) {
    final when = candidate.capturedAtMillis > 0
        ? DateTime.fromMillisecondsSinceEpoch(
            candidate.capturedAtMillis,
          ).toLocal().toString().split('.').first
        : '';
    if (candidate.isComplete) {
      return ListTile(
        leading: const Icon(Icons.sim_card_download_outlined),
        title: Text(candidate.title.isEmpty ? 'eSIM download' : candidate.title),
        subtitle: Text(
          '${candidate.activationCode!.smdpAddress}'
          '${when.isEmpty ? '' : ' · $when'}\n'
          'Complete activation code captured. Tap to create its QR.',
        ),
        isThreeLine: true,
        trailing: const Icon(Icons.qr_code_2),
        onTap: () => _select(candidate.activationCode!),
      );
    }
    final missing = candidate.smdpAddress == null
        ? 'no SM-DP+ address or Matching ID'
        : 'SM-DP+ ${candidate.smdpAddress} but no Matching ID';
    return ListTile(
      leading: const Icon(Icons.warning_amber_outlined),
      title: Text(candidate.title.isEmpty ? 'eSIM download' : candidate.title),
      subtitle: Text(
        'Incomplete: the notification contained $missing, so no QR can '
        'be created from it. Android keeps the full pending-download '
        'data inside the system/carrier app. Paste the full code below '
        'if the carrier gave you one.'
        '${when.isEmpty ? '' : '\n$when · ${candidate.sourcePackage}'}',
      ),
      isThreeLine: true,
    );
  }
}
