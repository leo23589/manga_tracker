import AuthenticationServices
import Cocoa
import CryptoKit
import FlutterMacOS

class MainFlutterWindow: NSWindow, ASWebAuthenticationPresentationContextProviding {
  private static let googleAuthChannelName = "com.manga_tracker/google_auth"
  private static let defaultDriveScopes = ["https://www.googleapis.com/auth/drive.appdata"]

  private var googleAuthChannel: FlutterMethodChannel?
  private var activeAuthSession: ASWebAuthenticationSession?
  private var currentSession: StoredGoogleSession?

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    currentSession = loadStoredSession()
    setupGoogleAuthChannel(messenger: flutterViewController.engine.binaryMessenger)

    super.awakeFromNib()
  }

  func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
    return self
  }

  // MARK: - Channel Setup

  private func setupGoogleAuthChannel(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(
      name: Self.googleAuthChannelName,
      binaryMessenger: messenger
    )
    self.googleAuthChannel = channel

    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(FlutterError(
          code: "WINDOW_UNAVAILABLE",
          message: "Main window is no longer available.",
          details: nil
        ))
        return
      }

      switch call.method {
      case "signIn":
        let args = call.arguments as? [String: Any]
        let scopes = (args?["scopes"] as? [String]) ?? Self.defaultDriveScopes
        self.handleSignIn(scopes: scopes, result: result)

      case "signInSilently":
        let args = call.arguments as? [String: Any]
        let scopes = (args?["scopes"] as? [String]) ?? Self.defaultDriveScopes
        self.handleSignInSilently(requiredScopes: scopes, result: result)

      case "getAccessToken":
        self.handleGetAccessToken(result: result)

      case "signOut":
        self.handleSignOut(result: result)

      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  // MARK: - OAuth Configuration

  private func resolveOAuthConfig() -> (clientID: String, reversedClientID: String)? {
    var clientID: String?
    var reversedClientID: String?

    if let plistPath = Bundle.main.path(forResource: "GoogleService-Info", ofType: "plist"),
       let plistDict = NSDictionary(contentsOfFile: plistPath) as? [String: Any] {
      clientID = plistDict["CLIENT_ID"] as? String
      reversedClientID = plistDict["REVERSED_CLIENT_ID"] as? String
    }

    if clientID == nil || clientID!.isEmpty {
      clientID = Bundle.main.object(forInfoDictionaryKey: "GIDClientID") as? String
    }

    guard let resolvedClientID = clientID, !resolvedClientID.isEmpty else {
      return nil
    }

    if reversedClientID == nil || reversedClientID!.isEmpty {
      let reversed = resolvedClientID.split(separator: ".").reversed().joined(separator: ".")
      reversedClientID = reversed
    }

    guard let resolvedReversed = reversedClientID, !resolvedReversed.isEmpty else {
      return nil
    }

    return (resolvedClientID, resolvedReversed)
  }

  // MARK: - Sign In (ASWebAuthenticationSession + PKCE)

  private func handleSignIn(scopes: [String], result: @escaping FlutterResult) {
    guard let config = resolveOAuthConfig() else {
      result(FlutterError(
        code: "MISSING_CONFIG",
        message: "GoogleService-Info.plist / GIDClientID is missing.",
        details: nil
      ))
      return
    }

    let pkce = PKCEGenerator.generate()
    let state = UUID().uuidString
    let redirectURI = "\(config.reversedClientID):/oauth2redirect"

    var allScopes = ["openid", "email", "profile"]
    for scope in scopes where !allScopes.contains(scope) {
      allScopes.append(scope)
    }

    var authComponents = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
    authComponents.queryItems = [
      URLQueryItem(name: "client_id", value: config.clientID),
      URLQueryItem(name: "redirect_uri", value: redirectURI),
      URLQueryItem(name: "response_type", value: "code"),
      URLQueryItem(name: "scope", value: allScopes.joined(separator: " ")),
      URLQueryItem(name: "code_challenge", value: pkce.challenge),
      URLQueryItem(name: "code_challenge_method", value: "S256"),
      URLQueryItem(name: "state", value: state),
      URLQueryItem(name: "prompt", value: "select_account"),
    ]

    guard let authURL = authComponents.url else {
      result(FlutterError(code: "INVALID_AUTH_URL", message: "Failed to build Google OAuth URL.", details: nil))
      return
    }

    let session = ASWebAuthenticationSession(
      url: authURL,
      callbackURLScheme: config.reversedClientID
    ) { [weak self] callbackURL, error in
      DispatchQueue.main.async {
        guard let self else { return }
        self.activeAuthSession = nil

        if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
          result(nil)
          return
        }
        if let error {
          result(FlutterError(
            code: "SIGN_IN_FAILED",
            message: error.localizedDescription,
            details: nil
          ))
          return
        }

        guard let callbackURL,
              let components = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false) else {
          result(FlutterError(code: "INVALID_CALLBACK", message: "Invalid OAuth callback URL.", details: nil))
          return
        }

        let queryItems = components.queryItems ?? []
        if let oauthError = queryItems.first(where: { $0.name == "error" })?.value {
          if oauthError == "access_denied" {
            result(FlutterError(
              code: "ACCESS_DENIED",
              message: "Google OAuth access denied.",
              details: nil
            ))
          } else {
            result(FlutterError(
              code: "OAUTH_ERROR",
              message: "Google OAuth error: \(oauthError)",
              details: nil
            ))
          }
          return
        }

        let returnedState = queryItems.first(where: { $0.name == "state" })?.value
        guard returnedState == state else {
          result(FlutterError(code: "STATE_MISMATCH", message: "OAuth state mismatch.", details: nil))
          return
        }

        guard let code = queryItems.first(where: { $0.name == "code" })?.value, !code.isEmpty else {
          result(FlutterError(code: "MISSING_CODE", message: "Missing OAuth authorization code.", details: nil))
          return
        }

        self.exchangeAuthorizationCode(
          code: code,
          codeVerifier: pkce.verifier,
          clientID: config.clientID,
          redirectURI: redirectURI,
          requestedScopes: allScopes,
          result: result
        )
      }
    }

    session.presentationContextProvider = self
    session.prefersEphemeralWebBrowserSession = false
    self.activeAuthSession = session

    if !session.start() {
      self.activeAuthSession = nil
      result(FlutterError(code: "SESSION_START_FAILED", message: "Could not start authentication session.", details: nil))
    }
  }

  private func exchangeAuthorizationCode(
    code: String,
    codeVerifier: String,
    clientID: String,
    redirectURI: String,
    requestedScopes: [String],
    result: @escaping FlutterResult
  ) {
    var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
    request.httpMethod = "POST"
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    request.httpBody = formURLEncoded([
      ("grant_type", "authorization_code"),
      ("code", code),
      ("client_id", clientID),
      ("redirect_uri", redirectURI),
      ("code_verifier", codeVerifier),
    ])

    URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
      guard let self else { return }

      if let error {
        DispatchQueue.main.async {
          result(FlutterError(code: "TOKEN_EXCHANGE_FAILED", message: error.localizedDescription, details: nil))
        }
        return
      }

      guard let data,
            let httpResponse = response as? HTTPURLResponse,
            (200..<300).contains(httpResponse.statusCode),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let accessToken = json["access_token"] as? String,
            !accessToken.isEmpty else {
        let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? "Unknown error"
        DispatchQueue.main.async {
          result(FlutterError(code: "TOKEN_EXCHANGE_FAILED", message: "Failed to exchange OAuth code.", details: body))
        }
        return
      }

      let refreshToken = (json["refresh_token"] as? String) ?? self.currentSession?.refreshToken
      let expiresIn = (json["expires_in"] as? TimeInterval) ?? 3600
      let expirationDate = Date().addingTimeInterval(expiresIn)
      let scopeString = json["scope"] as? String
      let grantedScopes = scopeString?.split(separator: " ").map(String.init) ?? requestedScopes

      let jwtProfile = (json["id_token"] as? String).flatMap { self.decodeJWTProfile($0) }

      let finalizeSession: (String, String) -> Void = { email, displayName in
        let stored = StoredGoogleSession(
          accessToken: accessToken,
          refreshToken: refreshToken,
          expirationEpochMs: Int(expirationDate.timeIntervalSince1970 * 1000),
          email: email,
          displayName: displayName,
          grantedScopes: grantedScopes
        )
        DispatchQueue.main.async {
          self.currentSession = stored
          self.saveStoredSession(stored)
          result(self.sessionPayload(for: stored))
        }
      }

      if let profile = jwtProfile, !profile.email.isEmpty {
        finalizeSession(profile.email, profile.name)
      } else {
        self.fetchUserInfo(accessToken: accessToken) { email, name in
          finalizeSession(email, name)
        }
      }
    }.resume()
  }

  // MARK: - Silent Sign In & Token Refresh

  private func handleSignInSilently(requiredScopes: [String], result: @escaping FlutterResult) {
    guard let session = currentSession ?? loadStoredSession() else {
      result(nil)
      return
    }
    currentSession = session

    let granted = Set(session.grantedScopes)
    guard requiredScopes.allSatisfy({ granted.contains($0) }) else {
      result(nil)
      return
    }

    if !isTokenExpiringSoon(session) {
      result(sessionPayload(for: session))
      return
    }

    refreshSession(session) { [weak self] refreshed, _ in
      DispatchQueue.main.async {
        guard let self, let refreshed else {
          result(nil)
          return
        }
        result(self.sessionPayload(for: refreshed))
      }
    }
  }

  private func handleGetAccessToken(result: @escaping FlutterResult) {
    guard let session = currentSession ?? loadStoredSession() else {
      result(nil)
      return
    }
    currentSession = session

    if !isTokenExpiringSoon(session) {
      result(session.accessToken)
      return
    }

    refreshSession(session) { refreshed, errorMessage in
      DispatchQueue.main.async {
        if let refreshed {
          result(refreshed.accessToken)
        } else {
          result(FlutterError(
            code: "TOKEN_REFRESH_FAILED",
            message: errorMessage ?? "Failed to refresh Google access token.",
            details: nil
          ))
        }
      }
    }
  }

  private func refreshSession(
    _ session: StoredGoogleSession,
    completion: @escaping (StoredGoogleSession?, String?) -> Void
  ) {
    guard let refreshToken = session.refreshToken, !refreshToken.isEmpty,
          let config = resolveOAuthConfig() else {
      completion(nil, "No refresh token available. Please sign in again.")
      return
    }

    var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
    request.httpMethod = "POST"
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    request.httpBody = formURLEncoded([
      ("grant_type", "refresh_token"),
      ("client_id", config.clientID),
      ("refresh_token", refreshToken),
    ])

    URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
      guard let self else { return }

      if let error {
        completion(nil, error.localizedDescription)
        return
      }

      guard let data,
            let httpResponse = response as? HTTPURLResponse,
            (200..<300).contains(httpResponse.statusCode),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let accessToken = json["access_token"] as? String,
            !accessToken.isEmpty else {
        let body = data.flatMap { String(data: $0, encoding: .utf8) }
        completion(nil, body ?? "Token refresh failed.")
        return
      }

      let expiresIn = (json["expires_in"] as? TimeInterval) ?? 3600
      let expirationDate = Date().addingTimeInterval(expiresIn)
      let scopeString = json["scope"] as? String
      let updatedScopes = scopeString?.split(separator: " ").map(String.init) ?? session.grantedScopes

      let updated = StoredGoogleSession(
        accessToken: accessToken,
        refreshToken: (json["refresh_token"] as? String) ?? session.refreshToken,
        expirationEpochMs: Int(expirationDate.timeIntervalSince1970 * 1000),
        email: session.email,
        displayName: session.displayName,
        grantedScopes: updatedScopes
      )

      DispatchQueue.main.async {
        self.currentSession = updated
        self.saveStoredSession(updated)
        completion(updated, nil)
      }
    }.resume()
  }

  // MARK: - Sign Out

  private func handleSignOut(result: @escaping FlutterResult) {
    let tokenToRevoke = currentSession?.refreshToken ?? currentSession?.accessToken
    currentSession = nil
    deleteStoredSession()

    if let token = tokenToRevoke, !token.isEmpty {
      var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/revoke")!)
      request.httpMethod = "POST"
      request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
      request.httpBody = formURLEncoded([("token", token)])
      URLSession.shared.dataTask(with: request).resume()
    }

    result(true)
  }

  // MARK: - User Info & JWT Helpers

  private func decodeJWTProfile(_ jwt: String) -> (email: String, name: String)? {
    let segments = jwt.split(separator: ".")
    guard segments.count >= 2 else { return nil }
    var base64 = String(segments[1])
      .replacingOccurrences(of: "-", with: "+")
      .replacingOccurrences(of: "_", with: "/")
    let remainder = base64.count % 4
    if remainder != 0 {
      base64.append(String(repeating: "=", count: 4 - remainder))
    }
    guard let payloadData = Data(base64Encoded: base64),
          let json = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any] else {
      return nil
    }
    let email = (json["email"] as? String) ?? ""
    let name = (json["name"] as? String) ?? ""
    return (email, name)
  }

  private func fetchUserInfo(accessToken: String, completion: @escaping (String, String) -> Void) {
    var request = URLRequest(url: URL(string: "https://www.googleapis.com/oauth2/v3/userinfo")!)
    request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

    URLSession.shared.dataTask(with: request) { data, _, _ in
      guard let data,
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        completion("", "")
        return
      }
      let email = (json["email"] as? String) ?? ""
      let name = (json["name"] as? String) ?? ""
      completion(email, name)
    }.resume()
  }

  // MARK: - Local Sandboxed Session Storage

  private func sessionFileURL() -> URL? {
    guard let appSupport = FileManager.default.urls(
      for: .applicationSupportDirectory,
      in: .userDomainMask
    ).first else {
      return nil
    }
    let dir = appSupport.appendingPathComponent(Bundle.main.bundleIdentifier ?? "manga_tracker", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent("google_auth_session.json")
  }

  private func loadStoredSession() -> StoredGoogleSession? {
    guard let url = sessionFileURL(),
          let data = try? Data(contentsOf: url) else {
      return nil
    }
    return try? JSONDecoder().decode(StoredGoogleSession.self, from: data)
  }

  private func saveStoredSession(_ session: StoredGoogleSession) {
    guard let url = sessionFileURL(),
          let data = try? JSONEncoder().encode(session) else {
      return
    }
    try? data.write(to: url, options: .atomic)
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
  }

  private func deleteStoredSession() {
    guard let url = sessionFileURL() else { return }
    try? FileManager.default.removeItem(at: url)
  }

  private func isTokenExpiringSoon(_ session: StoredGoogleSession) -> Bool {
    let expirationDate = Date(timeIntervalSince1970: TimeInterval(session.expirationEpochMs) / 1000.0)
    return expirationDate.timeIntervalSinceNow <= 60
  }

  private func sessionPayload(for session: StoredGoogleSession) -> [String: Any] {
    return [
      "accessToken": session.accessToken,
      "email": session.email,
      "displayName": session.displayName,
      "grantedScopes": session.grantedScopes,
      "expirationEpochMs": session.expirationEpochMs,
    ]
  }

  private func formURLEncoded(_ params: [(String, String)]) -> Data {
    let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    let encoded = params.map { key, value in
      let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
      let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
      return "\(k)=\(v)"
    }.joined(separator: "&")
    return Data(encoded.utf8)
  }
}

private struct StoredGoogleSession: Codable {
  let accessToken: String
  let refreshToken: String?
  let expirationEpochMs: Int
  let email: String
  let displayName: String
  let grantedScopes: [String]
}

private enum PKCEGenerator {
  static func generate() -> (verifier: String, challenge: String) {
    var bytes = [UInt8](repeating: 0, count: 32)
    _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    let verifier = base64URLEncode(Data(bytes))
    let hash = SHA256.hash(data: Data(verifier.utf8))
    let challenge = base64URLEncode(Data(hash))
    return (verifier, challenge)
  }

  private static func base64URLEncode(_ data: Data) -> String {
    return data.base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }
}
