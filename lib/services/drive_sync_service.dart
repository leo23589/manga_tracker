import 'dart:async';
import 'dart:convert';
import 'dart:io' show File, Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

class DriveSyncService extends ChangeNotifier {
  static const MethodChannel _authChannel = MethodChannel('com.manga_tracker/google_auth');
  static const String _driveAppDataScope = 'https://www.googleapis.com/auth/drive.appdata';
  static const String _backupFileName = 'manga_tracker_backup.json';

  static const String _driveFilesEndpoint = 'https://www.googleapis.com/drive/v3/files';
  static const String _driveUploadEndpoint = 'https://www.googleapis.com/upload/drive/v3/files';

  String? _accessToken;
  String? _currentUserEmail;
  String? _currentUserName;
  String? _lastError;
  DateTime? _lastBackupTime;
  DateTime? _lastSyncedRemoteTimeUtc;

  bool _isSigningIn = false;
  bool _isSyncing = false;
  bool _autoBackupEnabled = true;
  bool _hasUnsyncedLocalChanges = false;
  Timer? _autoBackupDebouncer;

  late final Future<void> _settingsLoaded;
  Future<void>? _silentSignInFuture;

  DriveSyncService() {
    _settingsLoaded = _loadSettings();
  }

  bool get isSupported => !kIsWeb && (Platform.isMacOS || Platform.isAndroid);
  bool get isSigningIn => _isSigningIn;
  bool get isSyncing => _isSyncing;
  bool get autoBackupEnabled => _autoBackupEnabled;
  bool get isConnected => _accessToken != null && _accessToken!.isNotEmpty;
  String? get currentUserEmail => _currentUserEmail;
  String? get currentUserName => _currentUserName;
  String? get lastError => _lastError;
  DateTime? get lastBackupTime => _lastBackupTime;

  Future<File> _settingsFile() async {
    final dir = await getApplicationDocumentsDirectory();
    return File('${dir.path}/drive_sync_settings.json');
  }

  Future<void> _loadSettings() async {
    try {
      final file = await _settingsFile();
      if (await file.exists()) {
        final raw = await file.readAsString();
        final data = jsonDecode(raw) as Map<String, dynamic>;
        final savedAuto = data['autoBackupEnabled'];
        if (savedAuto is bool) {
          _autoBackupEnabled = savedAuto;
        }
        final savedUnsynced = data['hasUnsyncedLocalChanges'];
        if (savedUnsynced is bool) {
          _hasUnsyncedLocalChanges = savedUnsynced;
        }
        final savedRemoteTime = data['lastSyncedRemoteTimeUtc'];
        if (savedRemoteTime is String && savedRemoteTime.isNotEmpty) {
          _lastSyncedRemoteTimeUtc = DateTime.tryParse(savedRemoteTime)?.toUtc();
        }
        notifyListeners();
      }
    } catch (e) {
      debugPrint('Could not load Drive sync settings: $e');
    }
  }

  Future<void> _saveSettings() async {
    try {
      final file = await _settingsFile();
      await file.writeAsString(jsonEncode(<String, dynamic>{
        'autoBackupEnabled': _autoBackupEnabled,
        'hasUnsyncedLocalChanges': _hasUnsyncedLocalChanges,
        if (_lastSyncedRemoteTimeUtc != null)
          'lastSyncedRemoteTimeUtc': _lastSyncedRemoteTimeUtc!.toIso8601String(),
      }));
    } catch (e) {
      debugPrint('Could not save Drive sync settings: $e');
    }
  }

  Future<void> setAutoBackupEnabled(bool enabled) async {
    if (_autoBackupEnabled == enabled) return;
    _autoBackupEnabled = enabled;
    if (!enabled) {
      _autoBackupDebouncer?.cancel();
    }
    notifyListeners();
    await _saveSettings();
  }

  void scheduleAutoBackup(Future<String> Function() getExportJson) {
    _hasUnsyncedLocalChanges = true;
    unawaited(_saveSettings());

    if (!isSupported || !isConnected || !_autoBackupEnabled) return;
    _autoBackupDebouncer?.cancel();
    _autoBackupDebouncer = Timer(const Duration(seconds: 5), () async {
      if (!isConnected || !_autoBackupEnabled || _isSyncing) return;
      try {
        final jsonString = await getExportJson();
        await backupToDrive(jsonString);
      } catch (e) {
        debugPrint('Auto-backup to Google Drive failed: $e');
      }
    });
  }

  @override
  void dispose() {
    _autoBackupDebouncer?.cancel();
    super.dispose();
  }

  Future<void> signInSilently() async {
    if (!isSupported) return;
    if (_silentSignInFuture != null) {
      return _silentSignInFuture!;
    }
    _silentSignInFuture = _doSignInSilently();
    try {
      await _silentSignInFuture;
    } finally {
      _silentSignInFuture = null;
    }
  }

  Future<void> _doSignInSilently() async {
    try {
      final result = await _authChannel.invokeMapMethod<String, dynamic>(
        'signInSilently',
        <String, dynamic>{'scopes': <String>[_driveAppDataScope]},
      );
      if (result != null) {
        _applyAuthPayload(result);
        notifyListeners();
        await refreshBackupMetadata();
      }
    } on MissingPluginException {
      // Native auth channel unavailable on this platform.
    } catch (e) {
      debugPrint('Silent Google Sign-In skipped: $e');
    }
  }

  /// Automatically pulls the latest Drive backup at app launch when connected
  /// and auto-sync is enabled, without clobbering unsynced offline edits.
  Future<String?> pullBackupOnStartup({required bool localIsEmpty}) async {
    if (!isSupported) return null;
    try {
      await _settingsLoaded;
      if (!_autoBackupEnabled) return null;

      if (!isConnected) {
        await signInSilently().timeout(const Duration(seconds: 6));
      }
      if (!isConnected) return null;

      final token = await _getValidAccessToken().timeout(const Duration(seconds: 6));
      if (token == null) return null;

      final existingFile = await _findExistingBackupFile(token).timeout(const Duration(seconds: 6));
      if (existingFile == null) return null;

      _lastBackupTime = existingFile.modifiedTime ?? _lastBackupTime;
      final remoteUtc = existingFile.modifiedTime?.toUtc();
      final bool remoteIsNewer = remoteUtc != null &&
          (_lastSyncedRemoteTimeUtc == null || remoteUtc.isAfter(_lastSyncedRemoteTimeUtc!));

      final bool shouldPull = localIsEmpty || (!_hasUnsyncedLocalChanges && remoteIsNewer);
      if (!shouldPull) {
        notifyListeners();
        return null;
      }

      final downloadUri = Uri.parse('$_driveFilesEndpoint/${existingFile.id}').replace(
        queryParameters: <String, String>{'alt': 'media'},
      );
      final response = await http
          .get(downloadUri, headers: _authHeaders(token))
          .timeout(const Duration(seconds: 8));
      if (response.statusCode != 200) {
        debugPrint('Startup Drive pull failed (${response.statusCode}): ${response.body}');
        return null;
      }

      if (remoteUtc != null) {
        _lastSyncedRemoteTimeUtc = remoteUtc;
      }
      _hasUnsyncedLocalChanges = false;
      await _saveSettings();
      notifyListeners();
      return utf8.decode(response.bodyBytes);
    } catch (e) {
      debugPrint('Startup Drive pull skipped: $e');
      return null;
    }
  }

  Future<bool> signIn() async {
    if (!isSupported) {
      _lastError = 'Native Google Sign-In is currently configured for macOS and Android.';
      notifyListeners();
      return false;
    }
    if (isConnected) return true;

    _isSigningIn = true;
    _lastError = null;
    notifyListeners();

    try {
      final result = await _authChannel.invokeMapMethod<String, dynamic>(
        'signIn',
        <String, dynamic>{'scopes': <String>[_driveAppDataScope]},
      );

      _isSigningIn = false;
      if (result == null) {
        // User canceled sign-in.
        notifyListeners();
        return false;
      }

      _applyAuthPayload(result);
      notifyListeners();

      await refreshBackupMetadata();
      return isConnected;
    } on PlatformException catch (e) {
      _isSigningIn = false;
      _lastError = e.message ?? 'Google Sign-In failed (${e.code}).';
      debugPrint('Error signing into Google Drive: ${e.code} - ${e.message}');
      notifyListeners();
      return false;
    } on MissingPluginException {
      _isSigningIn = false;
      _lastError = 'Native Google Sign-In channel is not registered.';
      notifyListeners();
      return false;
    } catch (e) {
      _isSigningIn = false;
      _lastError = 'Unexpected error during Google Sign-In: $e';
      debugPrint('Error signing into Google Drive: $e');
      notifyListeners();
      return false;
    }
  }

  Future<void> signOut() async {
    _autoBackupDebouncer?.cancel();
    if (isSupported) {
      try {
        await _authChannel.invokeMethod<bool>('signOut');
      } catch (e) {
        debugPrint('Error signing out from native Google Sign-In: $e');
      }
    }
    _accessToken = null;
    _currentUserEmail = null;
    _currentUserName = null;
    _lastBackupTime = null;
    _lastError = null;
    notifyListeners();
  }

  void _applyAuthPayload(Map<String, dynamic> payload) {
    final token = payload['accessToken'] as String?;
    final email = payload['email'] as String?;
    final name = payload['displayName'] as String?;

    _accessToken = (token != null && token.isNotEmpty) ? token : null;
    _currentUserEmail = (email != null && email.isNotEmpty) ? email : null;
    _currentUserName = (name != null && name.isNotEmpty) ? name : null;
  }

  Future<String?> _getValidAccessToken() async {
    if (!isSupported) return null;
    try {
      final refreshed = await _authChannel.invokeMethod<String>('getAccessToken');
      if (refreshed != null && refreshed.isNotEmpty) {
        _accessToken = refreshed;
        return refreshed;
      }
    } catch (e) {
      debugPrint('Error refreshing Google access token: $e');
    }
    return _accessToken;
  }

  Map<String, String> _authHeaders(String accessToken, {Map<String, String>? extra}) {
    return <String, String>{
      'Authorization': 'Bearer $accessToken',
      ...?extra,
    };
  }

  Future<_DriveFileInfo?> _findExistingBackupFile(String accessToken) async {
    final uri = Uri.parse(_driveFilesEndpoint).replace(
      queryParameters: <String, String>{
        'spaces': 'appDataFolder',
        'q': "name='$_backupFileName' and trashed=false",
        'fields': 'files(id,name,modifiedTime)',
        'orderBy': 'modifiedTime desc',
      },
    );

    final response = await http.get(uri, headers: _authHeaders(accessToken));
    if (response.statusCode != 200) {
      throw HttpExceptionWithStatus(
        response.statusCode,
        'Drive file search failed (${response.statusCode}): ${response.body}',
      );
    }

    final decoded = jsonDecode(response.body) as Map<String, dynamic>;
    final files = decoded['files'] as List<dynamic>?;
    if (files == null || files.isEmpty) return null;

    final first = files.first as Map<String, dynamic>;
    final id = first['id'] as String?;
    if (id == null || id.isEmpty) return null;

    DateTime? modifiedTime;
    final modifiedStr = first['modifiedTime'] as String?;
    if (modifiedStr != null) {
      modifiedTime = DateTime.tryParse(modifiedStr)?.toLocal();
    }
    return _DriveFileInfo(id: id, modifiedTime: modifiedTime);
  }

  Future<void> refreshBackupMetadata() async {
    if (!isConnected) return;
    try {
      final token = await _getValidAccessToken();
      if (token == null) return;
      final fileInfo = await _findExistingBackupFile(token);
      _lastBackupTime = fileInfo?.modifiedTime;
      notifyListeners();
    } catch (e) {
      debugPrint('Could not fetch Drive backup metadata: $e');
    }
  }

  Future<bool> backupToDrive(String jsonString) async {
    _isSyncing = true;
    _lastError = null;
    notifyListeners();

    try {
      final token = await _getValidAccessToken();
      if (token == null) {
        _lastError = 'Not signed in to Google Drive.';
        _isSyncing = false;
        notifyListeners();
        return false;
      }

      final existingFile = await _findExistingBackupFile(token);
      final bodyBytes = utf8.encode(jsonString);

      http.Response response;
      if (existingFile != null) {
        final updateUri = Uri.parse('$_driveUploadEndpoint/${existingFile.id}').replace(
          queryParameters: <String, String>{
            'uploadType': 'media',
            'fields': 'id,modifiedTime',
          },
        );
        response = await http.patch(
          updateUri,
          headers: _authHeaders(
            token,
            extra: <String, String>{'Content-Type': 'application/json; charset=UTF-8'},
          ),
          body: bodyBytes,
        );
      } else {
        final boundary = 'manga_tracker_boundary_${DateTime.now().millisecondsSinceEpoch}';
        final createUri = Uri.parse(_driveUploadEndpoint).replace(
          queryParameters: <String, String>{
            'uploadType': 'multipart',
            'fields': 'id,modifiedTime',
          },
        );

        final metadataJson = jsonEncode(<String, dynamic>{
          'name': _backupFileName,
          'parents': <String>['appDataFolder'],
          'mimeType': 'application/json',
        });

        final multipartBytes = <int>[
          ...utf8.encode('--$boundary\r\n'),
          ...utf8.encode('Content-Type: application/json; charset=UTF-8\r\n\r\n'),
          ...utf8.encode(metadataJson),
          ...utf8.encode('\r\n--$boundary\r\n'),
          ...utf8.encode('Content-Type: application/json; charset=UTF-8\r\n\r\n'),
          ...bodyBytes,
          ...utf8.encode('\r\n--$boundary--\r\n'),
        ];

        response = await http.post(
          createUri,
          headers: _authHeaders(
            token,
            extra: <String, String>{
              'Content-Type': 'multipart/related; boundary=$boundary',
            },
          ),
          body: multipartBytes,
        );
      }

      if (response.statusCode < 200 || response.statusCode >= 300) {
        _lastError = 'Backup failed (${response.statusCode}).';
        debugPrint('Drive backup failed (${response.statusCode}): ${response.body}');
        _isSyncing = false;
        notifyListeners();
        return false;
      }

      DateTime remoteUtc = DateTime.now().toUtc();
      try {
        final decoded = jsonDecode(response.body) as Map<String, dynamic>;
        final modifiedStr = decoded['modifiedTime'] as String?;
        if (modifiedStr != null) {
          remoteUtc = DateTime.tryParse(modifiedStr)?.toUtc() ?? remoteUtc;
        }
      } catch (_) {}

      _lastBackupTime = remoteUtc.toLocal();
      _lastSyncedRemoteTimeUtc = remoteUtc;
      _hasUnsyncedLocalChanges = false;
      await _saveSettings();
      _isSyncing = false;
      notifyListeners();
      return true;
    } catch (e) {
      _lastError = 'Error backing up to Google Drive: $e';
      debugPrint('Error backing up to Google Drive: $e');
      _isSyncing = false;
      notifyListeners();
      return false;
    }
  }

  Future<String?> restoreFromDrive() async {
    _isSyncing = true;
    _lastError = null;
    notifyListeners();

    try {
      final token = await _getValidAccessToken();
      if (token == null) {
        _lastError = 'Not signed in to Google Drive.';
        _isSyncing = false;
        notifyListeners();
        return null;
      }

      final existingFile = await _findExistingBackupFile(token);
      if (existingFile == null) {
        _lastError = 'No backup found in Google Drive.';
        _isSyncing = false;
        notifyListeners();
        return null;
      }

      final downloadUri = Uri.parse('$_driveFilesEndpoint/${existingFile.id}').replace(
        queryParameters: <String, String>{'alt': 'media'},
      );
      final response = await http.get(downloadUri, headers: _authHeaders(token));
      if (response.statusCode != 200) {
        _lastError = 'Restore failed (${response.statusCode}).';
        debugPrint('Drive restore failed (${response.statusCode}): ${response.body}');
        _isSyncing = false;
        notifyListeners();
        return null;
      }

      _lastBackupTime = existingFile.modifiedTime ?? _lastBackupTime;
      if (existingFile.modifiedTime != null) {
        _lastSyncedRemoteTimeUtc = existingFile.modifiedTime!.toUtc();
      }
      _hasUnsyncedLocalChanges = false;
      await _saveSettings();
      _isSyncing = false;
      notifyListeners();
      return utf8.decode(response.bodyBytes);
    } catch (e) {
      _lastError = 'Error restoring from Google Drive: $e';
      debugPrint('Error restoring from Google Drive: $e');
      _isSyncing = false;
      notifyListeners();
      return null;
    }
  }
}

class _DriveFileInfo {
  final String id;
  final DateTime? modifiedTime;

  const _DriveFileInfo({required this.id, this.modifiedTime});
}

class HttpExceptionWithStatus implements Exception {
  final int statusCode;
  final String message;

  const HttpExceptionWithStatus(this.statusCode, this.message);

  @override
  String toString() => message;
}
