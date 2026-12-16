# Google Sign-In & Google Drive Sync on macOS

## Statut actuel — Ce qui est déjà fait

L'intégration native macOS (100 % frameworks Apple natifs `AuthenticationServices` + `CryptoKit`, sans CocoaPods, sans `google_sign_in`, sans `googleapis_auth`, et sans erreur Keychain) et le branchement Flutter sont terminés :

- [x] **Fichiers de configuration Google locaux (ignorés par Git)** :
  - `macos/Runner/GoogleService-Info.plist` présent localement et copié dans les ressources du bundle `.app`.
  - `android/app/google-services.json` présent localement pour Android.
  - Les deux fichiers sont ajoutés dans `.gitignore` afin de ne pas être commités ni poussés.
- [x] **Build macOS 100 % SPM** : `flutter_local_notifications` mis à jour vers `^19.0.0` (compatible SPM), `macos/Podfile` et les includes Pods supprimés de `Flutter-Debug.xcconfig` / `Flutter-Release.xcconfig`, et `NotificationService` configuré pour macOS.
- [x] **URL Types & Client ID (`macos/Runner/Info.plist`)** : `GIDClientID` et `CFBundleURLTypes` (`REVERSED_CLIENT_ID`) configurés.
- [x] **Entitlements réseau** : `com.apple.security.network.client` activé dans `macos/Runner/DebugProfile.entitlements` et `macos/Runner/Release.entitlements`.
- [x] **MethodChannel Swift natif (`macos/Runner/MainFlutterWindow.swift`)** :
  - Authentification OAuth 2.0 + PKCE (`S256`) via `ASWebAuthenticationSession` (utilise le `CLIENT_ID` et `REVERSED_CLIENT_ID` de `GoogleService-Info.plist`).
  - Canal `com.manga_tracker/google_auth` implémenté avec `signIn`, `signInSilently`, `getAccessToken` (rafraîchissement automatique via `refresh_token`) et `signOut` (révocation + suppression locale) pour le scope `https://www.googleapis.com/auth/drive.appdata`.
  - Persistance de session dans le dossier `Application Support` sandboxé de l'app (`0600`) : fonctionne sans certificat Apple Developer ni entitlement Keychain Sharing.
- [x] **Service Flutter (`lib/services/drive_sync_service.dart`)** : appels directs à l'API REST Google Drive v3 via `http` (sauvegarde et restauration de `manga_tracker_backup.json` dans `appDataFolder`).
- [x] **Interface utilisateur (`lib/main.dart`, `lib/pages/stats_page.dart`)** : `DriveSyncService` enregistré dans `MultiProvider` et carte **Google Drive Sync** ajoutée dans *Settings & Stats → Backup & Restore*.

---

## Ce qu'il reste à faire

### 1. Vérifier la Google Drive API sur Google Cloud Console
- [ ] Activer la **Google Drive API** (`drive.googleapis.com`) sur le projet `manga-tracker-517213` :
  https://console.cloud.google.com/apis/library/drive.googleapis.com?project=manga-tracker-517213
- [ ] Vérifier que ton compte Google est bien ajouté dans les **Test users** (si l'app OAuth est en mode Testing) et que le scope `https://www.googleapis.com/auth/drive.appdata` est autorisé.

### 2. Tester le flux complet sur macOS
- [ ] Relancer l'application macOS (`flutter run -d macos`).
- [ ] Tester **Sign In** → **Backup to Drive** → redémarrer l'app pour vérifier la reconnexion automatique → tester **Restore from Drive** et **Sign Out**.

### 3. (Optionnel) Support Android / iOS
- [ ] `DriveSyncService.isSupported` est actuellement activé uniquement sur macOS. Pour activer Google Drive Sync sur Android ou iOS, implémenter le même `MethodChannel` (`com.manga_tracker/google_auth`) sur ces plateformes.
