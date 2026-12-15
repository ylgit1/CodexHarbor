#!/usr/bin/swift
import AppKit
import Foundation
import Security
import Darwin

// Unlock only Harbor's dedicated signing keychain. For interactive profiles
// the password is entered in a local secure field and never written to disk.
struct SigningProfile: Decodable {
    let identity: String
    let keychainPath: String
    let passwordPath: String?
    let promptOnUnlock: Bool?
}
func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

@MainActor
func unlockWithPrompt(_ keychain: SecKeychain, identity: String) -> OSStatus {
    let application = NSApplication.shared
    application.setActivationPolicy(.accessory)
    application.activate(ignoringOtherApps: true)
    let input = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
    input.placeholderString = "Harbor 签名密码"
    let alert = NSAlert()
    alert.messageText = "解锁 Harbor 专用签名钥匙串"
    alert.informativeText = "请输入你为证书 \(identity.suffix(8)) 设置的签名密码。"
    alert.addButton(withTitle: "解锁")
    alert.addButton(withTitle: "取消")
    alert.accessoryView = input
    alert.window.initialFirstResponder = input
    guard alert.runModal() == .alertFirstButtonReturn else { return errSecUserCanceled }
    let password = input.stringValue
    input.stringValue = ""
    guard !password.isEmpty else { return errSecAuthFailed }
    return password.withCString { SecKeychainUnlock(keychain, UInt32(password.utf8.count), $0, true) }
}

do {
    let nonInteractive = CommandLine.arguments.count == 3 && CommandLine.arguments[2] == "--non-interactive"
    guard CommandLine.arguments.count == 2 || nonInteractive else {
        fail("缺少本地签名配置，已停止打包")
    }
    let profileURL = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
    let profile = try JSONDecoder().decode(
        SigningProfile.self, from: Data(contentsOf: profileURL))
    let directory = profileURL.deletingLastPathComponent()
    let generation = URL(fileURLWithPath: profile.keychainPath).deletingLastPathComponent()
    let nested = generation.deletingLastPathComponent() == directory
        && generation.lastPathComponent.hasPrefix("generation-")
        && UUID(uuidString: String(generation.lastPathComponent.dropFirst("generation-".count))) != nil
    let interactive = profile.promptOnUnlock == true
    let expectedPasswordPath = generation.appendingPathComponent("keychain.password").path
    var generationInfo = stat()
    guard profile.identity.range(of: "^[A-Fa-f0-9]{40}$",
                                 options: .regularExpression) != nil,
          generation == directory || nested,
          lstat(generation.path, &generationInfo) == 0,
          (generationInfo.st_mode & S_IFMT) == S_IFDIR,
          generationInfo.st_uid == geteuid(), (generationInfo.st_mode & 0o077) == 0,
          profile.keychainPath == generation.appendingPathComponent("signing.keychain-db").path,
          interactive ? profile.passwordPath == nil : profile.passwordPath == expectedPasswordPath,
          FileManager.default.fileExists(atPath: profile.keychainPath) else {
        fail("固定签名配置不完整，已停止打包；不会改用临时签名")
    }
    SecKeychainSetUserInteractionAllowed(false)
    var keychain: SecKeychain?
    let opened = SecKeychainOpen(profile.keychainPath, &keychain)
    guard opened == errSecSuccess, let keychain else {
        fail("无法打开专用签名钥匙串（\(opened)），已停止打包")
    }
    var keychainStatus: SecKeychainStatus = 0
    let statusResult = SecKeychainGetStatus(keychain, &keychainStatus)
    guard statusResult == errSecSuccess else {
        fail("无法确认专用签名钥匙串状态（\(statusResult)），已停止打包")
    }
    // An explicitly unlocked keychain may be used without replaying a stale
    // stored password. Never reset, replace, or weaken its access controls.
    if keychainStatus & SecKeychainStatus(kSecUnlockStateStatus) == 0 {
        let status: OSStatus
        if let passwordPath = profile.passwordPath {
            let attributes = try FileManager.default.attributesOfItem(atPath: passwordPath)
            guard let owner = attributes[.ownerAccountID] as? NSNumber,
                  owner.uint32Value == geteuid(),
                  let mode = attributes[.posixPermissions] as? NSNumber,
                  mode.intValue & 0o077 == 0 else {
                fail("签名凭据文件必须仅供当前用户读写，已停止打包")
            }
            let password = try String(contentsOfFile: passwordPath, encoding: .utf8)
                .trimmingCharacters(in: .newlines)
            guard !password.isEmpty else { fail("签名凭据为空，已停止打包") }
            status = password.withCString {
                SecKeychainUnlock(keychain, UInt32(password.utf8.count), $0, true)
            }
        } else {
            guard !nonInteractive else {
                fail("专用签名钥匙串已锁定，需要在 Mac 上解锁；无人值守模式不会弹出密码框")
            }
            FileHandle.standardError.write(Data("请在 Mac 上输入 Harbor 签名钥匙串密码，或取消本次打包。\n".utf8))
            status = MainActor.assumeIsolated { unlockWithPrompt(keychain, identity: profile.identity) }
        }
        guard status == errSecSuccess else {
            fail("无法解锁专用签名钥匙串（\(status)）；请在钥匙串访问中解锁原钥匙串，不会自动更换签名身份")
        }
    }
    // codesign requires the identity's keychain on the user's search list,
    // even with --keychain. Append ours without changing existing entries or
    // the default login keychain.
    var searchList: CFArray?
    guard SecKeychainCopySearchList(&searchList) == errSecSuccess,
          let entries = searchList as? [SecKeychain] else {
        fail("无法读取签名钥匙串列表，已停止打包")
    }
    let alreadyListed = entries.contains { entry in
        var length: UInt32 = 4096
        var bytes = [CChar](repeating: 0, count: Int(length))
        let result = SecKeychainGetPath(entry, &length, &bytes)
        return result == errSecSuccess
            && String(cString: bytes) == profile.keychainPath
    }
    if !alreadyListed {
        guard SecKeychainSetSearchList((entries + [keychain]) as CFArray) == errSecSuccess else {
            fail("无法启用专用签名钥匙串，已停止打包")
        }
    }
} catch {
    fail("无法读取本地签名配置，已停止打包；不会改用临时签名")
}
