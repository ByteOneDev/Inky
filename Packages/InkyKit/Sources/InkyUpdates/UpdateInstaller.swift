import CryptoKit
import Foundation
import Security

/// Télécharge, vérifie puis installe une mise à jour.
///
/// Chaîne de confiance, du plus simple au plus fort :
/// 1. **HTTPS** vers github.com : personne ne modifie le fichier en route.
/// 2. **SHA-256** : l'archive correspond exactement à celle publiée.
/// 3. **Signature de code** : la nouvelle version DOIT être signée par le même
///    certificat que la version installée. Si la version installée est signée
///    « ad hoc » (sans certificat, ex. build de CI), on exige le certificat
///    officiel d'Inky, **épinglé** ci-dessous. Un attaquant qui prendrait le
///    contrôle de la page GitHub sans la clé privée serait donc refusé.
public struct UpdateInstaller: Sendable {
    public let bundleIdentifier: String
    /// Exigence de signature utilisée quand l'app installée est ad hoc.
    /// `nil` = pas d'épinglage (déconseillé : on retomberait sur la seule
    /// empreinte SHA-256, publiée au même endroit que l'archive).
    public let pinnedRequirement: String?
    let session: URLSession

    /// Certificat de signature des releases officielles (empreinte SHA-1 du
    /// certificat « feuille »). À mettre à jour si le certificat change.
    public static let officialRequirement =
        #"identifier "com.byteonedev.inky" and certificate leaf = H"1afc8f56400d6dc64a2aba31f57544612cda754c""#

    /// Taille maximale acceptée pour l'archive (l'app pèse ~20 Mo).
    static let maxArchiveSize = 300 * 1024 * 1024

    public init(bundleIdentifier: String, pinnedRequirement: String? = UpdateInstaller.officialRequirement, session: URLSession = .shared) {
        self.bundleIdentifier = bundleIdentifier
        self.pinnedRequirement = pinnedRequirement
        self.session = session
    }

    /// Extrait l'empreinte d'un fichier `.sha256` (« <64 hex>  <nom> »).
    /// Renvoie `nil` si ce n'est pas une empreinte SHA-256 valide.
    static func parseChecksum(_ text: String) -> String? {
        guard let first = text.split(whereSeparator: \.isWhitespace).first else { return nil }
        let hex = first.lowercased()
        guard hex.count == 64, hex.allSatisfy({ $0.isHexDigit }) else { return nil }
        return hex
    }

    /// Télécharge et vérifie la mise à jour. Renvoie l'app prête à installer.
    public func download(_ update: UpdateInfo, verifyingAgainst currentApp: URL) async throws -> URL {
        let workDir = FileManager.default.temporaryDirectory.appending(path: "InkyUpdate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        // 1. Archive + empreinte (on vérifie aussi le code HTTP : une page
        //    d'erreur ne doit pas être prise pour l'archive).
        let (archiveTemp, archiveResponse) = try await session.download(from: update.archiveURL)
        try Self.requireOK(archiveResponse)
        let archive = workDir.appending(path: "Inky.zip")
        try FileManager.default.moveItem(at: archiveTemp, to: archive)
        let size = try archive.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= Self.maxArchiveSize else { throw UpdateError.archiveTooLarge }
        let (checksumData, checksumResponse) = try await session.data(from: update.checksumURL)
        try Self.requireOK(checksumResponse)

        // 2. SHA-256 : le fichier .sha256 contient « <empreinte hex>  <nom> ».
        guard let expected = Self.parseChecksum(String(decoding: checksumData, as: UTF8.self)) else {
            throw UpdateError.checksumMismatch
        }
        let actual = SHA256.hash(data: try Data(contentsOf: archive, options: .mappedIfSafe)).map { String(format: "%02x", $0) }.joined()
        guard expected == actual else { throw UpdateError.checksumMismatch }

        // 3. Extraction avec ditto (l'outil d'Apple qui préserve signatures et attributs).
        let extracted = workDir.appending(path: "extracted")
        try run("/usr/bin/ditto", ["-x", "-k", archive.path, extracted.path])
        let newApp = extracted.appending(path: "Inky.app")
        guard FileManager.default.fileExists(atPath: newApp.path) else { throw UpdateError.invalidArchive }

        // 4. Bonne app, bonne version ?
        guard let info = Bundle(url: newApp)?.infoDictionary,
              info["CFBundleIdentifier"] as? String == bundleIdentifier,
              let versionString = info["CFBundleShortVersionString"] as? String,
              SemanticVersion(versionString) == update.version
        else { throw UpdateError.wrongApplication }

        // 5. Signature
        try Self.verifySignature(of: newApp, matching: currentApp, pinnedRequirement: pinnedRequirement)
        return newApp
    }

    static func requireOK(_ response: URLResponse) throws {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw UpdateError.badResponse(status) }
    }

    /// Remplace l'app installée par la nouvelle version, puis relance.
    ///
    /// Une app ne peut pas se remplacer elle-même pendant qu'elle tourne
    /// proprement : on lance un petit script shell indépendant qui attend la
    /// fin de notre processus, échange les dossiers, puis rouvre l'app.
    /// Après cet appel, l'app doit se terminer (`NSApp.terminate`).
    public func installAndRelaunch(newApp: URL, replacing currentApp: URL, pid: Int32) throws {
        let parent = currentApp.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: parent.path) else {
            throw UpdateError.installFailed("pas le droit d'écrire dans \(parent.path)")
        }
        // Sécurité : les chemins ne sont JAMAIS collés dans le texte du script
        // (un dossier nommé `$(commande)` ou contenant « " » permettrait
        // d'exécuter du code). Ils sont passés comme ARGUMENTS : "$1", "$2"…
        // que le shell ne réinterprète pas.
        let script = """
        #!/bin/sh
        # Script de mise à jour d'Inky (généré automatiquement).
        # $1 = PID d'Inky, $2 = app installée, $3 = nouvelle version
        PID="$1"; CURRENT="$2"; NEW="$3"; OLD="$2.old"
        while kill -0 "$PID" 2>/dev/null; do sleep 0.2; done
        rm -rf -- "$OLD"
        mv -- "$CURRENT" "$OLD" || exit 1
        if mv -- "$NEW" "$CURRENT"; then
          rm -rf -- "$OLD"
        else
          mv -- "$OLD" "$CURRENT"   # échec : on remet l'ancienne version
        fi
        xattr -dr com.apple.quarantine "$CURRENT" 2>/dev/null
        open "$CURRENT"
        """
        let scriptURL = newApp.deletingLastPathComponent().appending(path: "install.sh")
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [scriptURL.path, String(pid), currentApp.path, newApp.path]
        try process.run() // le script survit à la fermeture d'Inky
    }

    // MARK: - Signature de code

    /// Vérifie la nouvelle app : même certificat que l'app actuelle, ou, si
    /// celle-ci est ad hoc, le certificat officiel épinglé.
    static func verifySignature(of newApp: URL, matching currentApp: URL, pinnedRequirement: String?) throws {
        let newCode = try staticCode(newApp)
        let currentCode = try staticCode(currentApp)

        var requirement: SecRequirement?
        if !isAdHoc(currentCode) {
            // « Exigence désignée » de l'app actuelle, par ex. :
            // identifier "com.byteonedev.inky" and certificate leaf = H"1afc…"
            guard SecCodeCopyDesignatedRequirement(currentCode, [], &requirement) == errSecSuccess else {
                throw UpdateError.signatureInvalid
            }
        } else if let pinnedRequirement {
            guard SecRequirementCreateWithString(pinnedRequirement as CFString, [], &requirement) == errSecSuccess else {
                throw UpdateError.signatureInvalid
            }
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        guard SecStaticCodeCheckValidity(newCode, flags, requirement) == errSecSuccess else {
            throw UpdateError.signatureInvalid
        }
    }

    static func staticCode(_ url: URL) throws -> SecStaticCode {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else {
            throw UpdateError.signatureInvalid
        }
        return code
    }

    static func isAdHoc(_ code: SecStaticCode) -> Bool {
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any]
        else { return true }
        let flags = (dict[kSecCodeInfoFlags as String] as? UInt32) ?? 0
        let adHocFlag: UInt32 = 0x0002 // kSecCodeSignatureAdhoc
        return flags & adHocFlag != 0 || dict[kSecCodeInfoCertificates as String] == nil
    }

    private func run(_ tool: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw UpdateError.invalidArchive }
    }
}
