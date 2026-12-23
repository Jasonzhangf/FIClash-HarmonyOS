import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:path/path.dart' as p;

import 'app_localizations.dart';
import 'exception.dart';
import 'file.dart';
import 'link.dart';
import 'path.dart';
import 'system.dart';

const _ohosFilePickerChannel = MethodChannel(
  'miguelruivo.flutter.plugins.filepicker',
);

base class _OhosPlatformFile extends PlatformFile {
  _OhosPlatformFile({
    required this.name,
    required this.path,
    required this.uri,
    this.size,
  });

  @override
  final String name;

  @override
  final String path;

  @override
  final Uri uri;

  final int? size;

  @override
  XFile get xFile => XFile(path, name: name);

  @override
  int? lengthSync() => size;

  @override
  Future<int?> length() async {
    final length = size;
    if (length != null) {
      return length;
    }
    final file = File(path);
    return await file.exists() ? file.length() : null;
  }

  @override
  Future<Uint8List> readAsBytes() {
    return File(path).readAsBytes();
  }

  @override
  Stream<Uint8List> readAsByteStream() {
    return File(path).openRead().map((chunk) => Uint8List.fromList(chunk));
  }
}

bool _isPickerCancellation(Object error) {
  return error is PlatformException && error.code == 'cancelled';
}

class Picker {
  Future<PlatformFile?> pickerFile() async {
    if (system.isOhos) {
      return _pickOhosFile();
    }
    return FilePicker.pickFile(initialDirectory: await _initialDirectory);
  }

  Future<PlatformFile?> _pickOhosFile() async {
    List<dynamic>? picked;
    try {
      picked = await _ohosFilePickerChannel.invokeListMethod<dynamic>(
        'pickForFlClash',
        {
          'allowMultipleSelection': false,
          'allowedExtensions': const <String>[],
          'initialDirectory': '',
        },
      );
    } on PlatformException catch (error) {
      if (_isPickerCancellation(error)) {
        return null;
      }
      rethrow;
    }
    if (picked == null || picked.isEmpty) {
      return null;
    }
    final pickedFile = Map<String, dynamic>.from(picked.first as Map);
    final identifier = pickedFile['identifier'] as String?;
    if (identifier == null || identifier.isEmpty) {
      return null;
    }
    final resolved = await _ohosFilePickerChannel
        .invokeMapMethod<String, dynamic>('readForFlClash', {
          'uri': identifier,
          'withData': false,
        });
    if (resolved == null) {
      return null;
    }
    final path = resolved['path'] as String? ?? '';
    final name = resolved['name'] as String? ?? '';
    return _OhosPlatformFile(
      name: name.isEmpty ? p.basename(path) : name,
      path: path,
      uri: Uri.tryParse(identifier) ?? Uri.file(path),
      size: resolved['size'] as int?,
    );
  }

  Future<Uri?> saveFile(String fileName, Uint8List bytes) async {
    if (system.isOhos) {
      return _saveOhosFile(fileName, bytes);
    }
    final uri = await FilePicker.saveFile(
      fileName: fileName,
      initialDirectory: await _initialDirectory,
      bytes: bytes,
    );
    if (!system.isMobile && uri != null && uri.scheme == 'file') {
      final file = File(uri.toFilePath());
      await file.safeWriteAsBytes(bytes);
    }
    return uri;
  }

  Future<Uri?> _saveOhosFile(String fileName, Uint8List bytes) async {
    try {
      final path = await _ohosFilePickerChannel.invokeMethod<String>(
        'save',
        {
          'fileName': fileName,
          'initialDirectory': '',
          'bytes': bytes,
        },
      );
      if (path == null || path.isEmpty) {
        return null;
      }
      return Uri.tryParse(path) ?? Uri.file(path);
    } on PlatformException catch (error) {
      if (_isPickerCancellation(error)) {
        return null;
      }
      rethrow;
    }
  }

  /// The OHOS picker takes a file URI, not the app's sandbox path.
  Future<String> get _initialDirectory async =>
      system.isOhos ? '' : await appPath.downloadDirPath;

  Future<Uri?> saveFileWithPath(String fileName, String localPath) async {
    final localFile = File(localPath);
    if (!await localFile.exists()) {
      await localFile.create(recursive: true);
    }
    final bytes = await localFile.readAsBytes();
    if (system.isOhos) {
      final uri = await _saveOhosFile(fileName, bytes);
      await localFile.safeDelete();
      return uri;
    }
    final uri = await FilePicker.saveFile(
      fileName: fileName,
      initialDirectory: await _initialDirectory,
      bytes: bytes,
    );
    await localFile.safeDelete();
    return uri;
  }

  Future<String?> pickerConfigQRCode() async {
    final xFile = await ImagePicker().pickImage(source: ImageSource.gallery);
    if (xFile == null) {
      return null;
    }
    // Not through a throwaway MobileScannerController: disposing one clears
    // the platform scan window of a scanner page that is still open.
    final capture = await MobileScannerPlatform.instance.analyzeImage(
      xFile.path,
      formats: const [BarcodeFormat.qrCode],
    );
    final url = profileUrlFromQrCodes(
      capture?.barcodes.map((barcode) => barcode.rawValue) ?? const [],
    );
    if (url == null) {
      throw MessageException(currentAppLocalizations.pleaseUploadValidQrcode);
    }
    return url;
  }
}

extension PlatformFileExt on PlatformFile {
  Future<Uint8List> readBytes() {
    return readAsBytes();
  }
}

final picker = Picker();
