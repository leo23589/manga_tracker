# Google Sign-In & Google Drive Sync on macOS

## Current Status & Why it failed in Flutter
The automatic integration of Google Sign-In (`google_sign_in` package) via Dart/Flutter was intentionally rolled back. 
While the Android integration works seamlessly, the macOS integration requires manual configuration within Xcode that cannot be automated via Dart scripts alone. Furthermore, the `googleapis_auth` package currently throws `undefined_method` errors in the Dart compiler when targeting macOS due to conflicting platform-specific implementations.

## How to implement Google Sign-In on macOS (Native Approach)

If you strictly require Google Authentication on the macOS build of this application, you must bypass the standard Flutter `google_sign_in` wrapper and configure the native SDK directly in Xcode.

### Step 1: Xcode Setup
1. Open the macOS workspace: `open macos/Runner.xcworkspace`
2. Ensure your `GoogleService-Info.plist` is properly linked. Do not just paste it in the Finder folder. Drag and drop it into the `Runner` folder inside the Xcode interface and check the "Copy items if needed" box.

### Step 2: Configure URL Types
1. In Xcode, click on the **Runner** project in the left sidebar.
2. Go to the **Info** tab.
3. Scroll down to **URL Types** and click the `+` button.
4. Open your `GoogleService-Info.plist` file, copy the string next to `REVERSED_CLIENT_ID` (e.g., `com.googleusercontent.apps.12345...`).
5. Paste this reversed ID into the **URL Schemes** box in Xcode.

### Step 3: Entitlements
Ensure your application has the correct network permissions. Open `macos/Runner/DebugProfile.entitlements` and `Release.entitlements` and verify:
```xml
<key>com.apple.security.network.client</key>
<true/>
```

### Step 4: Native Swift Integration (Method Channels)
Since the Dart package fails to compile the macOS client correctly, you must write the Google Sign-In logic in Swift and pass the Auth Token back to Flutter using a `MethodChannel`.

1. Open `macos/Runner/MainFlutterWindow.swift`.
2. Import the native Google Sign-In SDK (`import GoogleSignIn`).
3. Set up a `FlutterMethodChannel` (e.g., `com.manga_tracker/google_auth`).
4. Implement the native `GIDSignIn.sharedInstance.signIn` function.
5. Once the Swift code successfully retrieves the Google Auth Token and the Google Drive Scopes, send the token back through the MethodChannel to your Dart code.
6. In your Dart code, use `googleapis_auth` manually with the raw access token provided by Swift instead of using the `google_sign_in` wrapper.

**Warning:** This is an advanced workflow that requires maintaining custom Swift code. If cloud synchronization is the only goal, migrating the local JSON storage to **Firebase Firestore** with Email/Password authentication is highly recommended as a more stable, cross-platform alternative.
