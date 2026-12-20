//
//  LaunchViewController.swift
//  AltStore
//
//  Created by Riley Testut on 7/30/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

@preconcurrency import UIKit

import SideSign
import UniformTypeIdentifiers
import CryptoKit
import SwiftUI
import CoreData
import Combine

final class LaunchViewController: UIViewController {
    private var didFinishLaunching = false
    private var retries = 0
    private var maxRetries = 3
    private var splashViewModel = SplashViewModel()
    private var destinationViewController: UIViewController?
    private var startTime: Date!

    override func viewDidLoad() {
        super.viewDidLoad()
        debugLog("[LaunchViewController] viewDidLoad()")
        // PersoStore : interface principale mono-app (gros bouton ON/OFF + statut des apps).
        // L'ancienne interface a onglets (AirStore) reste accessible via Reglages > Mes apps (avance).
        destinationViewController = UIHostingController(rootView: PersoHomeView())

        #if !os(tvOS)
            if !UserDefaults.standard.hasCompletedOnboarding {
                let hostingController = UIHostingController(rootView: OnboardingView { [weak self] in
                    Task { @MainActor in
                        self?.transitionToMainInterface()
                    }
                })
                embed(child: hostingController)
                return
            }
        #endif

        let splashHosting = UIHostingController(rootView: SplashView(viewModel: splashViewModel))
        embed(child: splashHosting)
    }

    @MainActor
    private func embed(child: UIViewController) {
        child.loadViewIfNeeded()
        addChild(child)
        child.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(child.view)
        child.didMove(toParent: self)

        NSLayoutConstraint.activate([
            child.view.topAnchor.constraint(equalTo: view.topAnchor),
            child.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            child.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            child.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        debugLog("LaunchViewController.viewDidAppear() invoked")
        super.viewDidAppear(animated)
        guard !didFinishLaunching else { return }
        startTime = Date()
        splashViewModel.updateStatus(NSLocalizedString("Starting…", comment: ""))
        
        // spin off the startup sequence concurrently
        Task.detached { [weak self] in
            await self?.runLaunchSequence()
        }
        Task.detached { [weak self] in
            await self?.doPostLaunch()
        }
    }

    private nonisolated func runLaunchSequence() async {
        guard await retries < maxRetries else { return }
        await MainActor.run{
            retries += 1
        }
        do {
            try await DatabaseManager.shared.start()
            await self.finishLaunching()
        } catch {
            await self.handleLaunchError(error, retryCallback: self.runLaunchSequence)
        }
    }

    private nonisolated func doPostLaunch() async {
        #if !targetEnvironment(simulator)
        await detectAndImportAccountFile()
        #endif
    }

    @MainActor
    func displayError(_ msg: String) {
        debugLog("[SideStore] \(msg)")
        let alert = UIAlertController(title: "Error launching AirStore", message: msg, preferredStyle: .alert)
        self.present(alert, animated: true)
    }
    
    func detectAndImportAccountFile() {
        let accountFileURL = FileManager.default.documentsDirectory.appendingPathComponent(AppConstants.accountConfigurationFileName)
        guard FileManager.default.fileExists(atPath: accountFileURL.path) else { return }
        guard let data = try? Data(contentsOf: accountFileURL) else { return }
        
        let checksum = SHA256.hash(data: data).compactMap { String(format: "%02x", $0) }.joined()
        guard checksum != UserDefaults.standard.acctFileChecksum else {
            debugLog("[LaunchViewController] Skipping import for \(accountFileURL.lastPathComponent): checksum unchanged.")
            return
        }

        let alert = ImportAccountAlertController.make(data: data, checksum: checksum, presentingViewController: self)
        self.present(alert, animated: true)
    }

    @MainActor
    func handleLaunchError(_ error: Error, retryCallback: (() async -> Void)? = nil) {
        let (title, message, extraActions) = self.parseLaunchErrorDetails(error, retryCallback: retryCallback)

        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        extraActions.forEach { alert.addAction($0) }
        alert.addAction(UIAlertAction(title: NSLocalizedString("Retry", comment: ""), style: .default) { _ in
            Task { await retryCallback?() }
        })
        present(alert, animated: true)
    }

    @MainActor
    private func parseLaunchErrorDetails(_ error: Error, retryCallback: (() async -> Void)?) -> (title: String, message: String, extraActions: [UIAlertAction]) {
        if let dbError = error as? DatabaseError {
            switch dbError {
            case .databaseDowngradeDetected(let reason):
                let resetAction = UIAlertAction(title: NSLocalizedString("Reset Database", comment: ""), style: .destructive) { [weak self] _ in
                    DatabaseManager.recreateDatabase()
                    Task {
                        await MainActor.run { self?.retries = 0 }
                        await retryCallback?()
                    }
                }
                return (
                    title: dbError.errorDescription ?? NSLocalizedString("Database Downgrade Detected", comment: ""),
                    message: reason,
                    extraActions: [resetAction]
                )
            case .missingAppGroup(let reason), .migrationFailed(let reason):
                return (
                    title: dbError.errorDescription ?? NSLocalizedString("Database Error", comment: ""),
                    message: reason,
                    extraActions: []
                )
            }
        }

        let nsError = error as NSError
        let title = nsError.userInfo[NSLocalizedFailureErrorKey] as? String ?? NSLocalizedString("Unable to Launch AirStore", comment: "")
        let desc = ([nsError.debugDescription] + nsError.underlyingErrors.map { ($0 as NSError).debugDescription }).joined(separator: "\n\n")
        return (title: title, message: desc, extraActions: [])
    }

    @MainActor
    func finishLaunching() async {
        guard !didFinishLaunching else { return }

        #if !os(tvOS)
            if !UserDefaults.standard.hasCompletedOnboarding {
                await AppManager.shared.reconcileInstalledApps()
                AppManager.shared.updateAllSources { _ in }
                updateKnownSources()
                didFinishLaunching = true
                return
            }
        #endif

        didFinishLaunching = true
        
        splashViewModel.updateStatus(NSLocalizedString("Loading apps…", comment: ""))
        await AppManager.shared.reconcileInstalledApps()
        splashViewModel.updateStatus(NSLocalizedString("Updating sources…", comment: ""))
        AppManager.shared.updateAllSources { result in
            guard case .failure(let error) = result else {
                // The same source refresh already knows whether anything is out of date; say so now
                // instead of waiting for a background fetch iOS may not run for hours.
                (UIApplication.shared.delegate as? AppDelegate)?.announceAvailableUpdates()
                return
            }
            debugLog("Failed to update sources on launch. \(error.localizedDescription)")
            
            let errorDesc = ErrorProcessing(.fullError).getDescription(error: error as NSError)
            debugLog("Failed to update sources on launch. \(errorDesc)")
            
            let toastView = ToastView(text: NSLocalizedString("Some sources were unable to load", comment: ""), detailText: nil)
            if let tabBarController = self.destinationViewController as? TabBarController {
                toastView.addTarget(tabBarController, action: #selector(TabBarController.presentSources), for: .touchUpInside)
            }
            let presentingViewController = (self.destinationViewController as? UITabBarController)?.selectedViewController
                ?? self.destinationViewController!
            toastView.show(in: presentingViewController)
        }
        updateKnownSources()
        splashViewModel.updateStatus(NSLocalizedString("Almost there…", comment: ""))

        let elapsed = abs(startTime.timeIntervalSinceNow)
        let remaining = elapsed >= 1 ? 0 : 1 - elapsed
        try? await Task.sleep(nanoseconds: UInt64(remaining * 500_000_000))

        transitionToMainInterface()
    }

    @MainActor
    private func transitionToMainInterface() {
        let destinationVC = destinationViewController!

        embed(child: destinationVC)

        // Set initial alpha for fade-in
        destinationVC.view.alpha = 0

        UIView.transition(with: view, duration: 0.3, options: .transitionCrossDissolve) { [self] in
            for child in self.children where child !== destinationVC {
                child.view.alpha = 0
            }

            destinationVC.view.alpha = 1
        } completion: { [self] _ in
            debugLog("[LaunchViewController] Transition complete - exiting LaunchViewController, handing off to TabBarController")
            for child in self.children where child !== destinationVC {
                child.willMove(toParent: nil)
                child.view.removeFromSuperview()
                child.removeFromParent()
            }
            self.destinationViewController = destinationVC
            
            Task.detached { @MainActor [weak self] in
                guard let self = self else { return }
                if AppBootManager.shared.needsPairingPrompt {
                    await AppBootManager.shared.promptForPairing(on: self)
                }
                
                // PersoStore : pas de prompt JIT (inutile pour notre usage mono-app).
            }
        }
    }

    func updateKnownSources() {
        AppManager.shared.updateKnownSources { result in
            switch result {
            case .failure(let error): debugLog("[SideStore] Failed to update known sources: \(error)")
            case .success((_, let blockedSources)):
                DatabaseManager.shared.persistentContainer.performBackgroundTask { context in
                    let blockedSourceIDs = Set(blockedSources.lazy.map { $0.identifier })
                    let blockedSourceURLs = Set(blockedSources.lazy.compactMap { $0.sourceURL })
                    let predicate = NSPredicate(format: "%K IN %@ OR %K IN %@", #keyPath(Source.identifier), blockedSourceIDs, #keyPath(Source.sourceURL), blockedSourceURLs)
                    let sourceErrors = Source.all(satisfying: predicate, in: context).map { source in
                        let blocked = blockedSources.first { $0.identifier == source.identifier }
                        return SourceError.blocked(source, bundleIDs: blocked?.bundleIDs, existingSource: source)
                    }
                    guard !sourceErrors.isEmpty else { return }
                    Task {
                        for error in sourceErrors {
                            let title = String(format: NSLocalizedString("%@ Blocked", comment: ""), error.$source.name)
                            let message = [error.localizedDescription, error.recoverySuggestion].compactMap { $0 }.joined(separator: "\n\n")
                            await self.presentAlert(title: title, message: message)
                        }
                    }
                }
            }
        }
    }
}

// MARK: - PersoStore : interface principale mono-app

struct PersoAppStatus: Identifiable {
    let id: String
    let name: String
    let expirationDate: Date
    let isSelf: Bool
}

@MainActor
final class PersoHomeModel: ObservableObject {
    @Published var apps: [PersoAppStatus] = []
    @Published var isActive: Bool
    @Published var isWorking = false
    @Published var statusText = ""
    @Published var errorText: String?

    private let defaults = UserDefaults.standard

    init() {
        self.isActive = UserDefaults.standard.bool(forKey: "persoIsActive")
    }

    var tunnelReachable: Bool {
        let config = ConnectionConfig.shared
        return config.tunnelPeerReachable || config.overrideTunnelPeerReachable
    }

    var authenticated: Bool {
        AuthManager.shared.isAuthenticated
    }

    private func fetchInstalledApps() -> [InstalledApp] {
        guard DatabaseManager.shared.isStarted else { return [] }
        let request = InstalledApp.fetchRequest() as! NSFetchRequest<InstalledApp>
        return (try? DatabaseManager.shared.viewContext.fetch(request)) ?? []
    }

    func loadApps() {
        let installed = fetchInstalledApps()
        let mapped = installed.map { app in
            PersoAppStatus(
                id: app.bundleIdentifier,
                name: app.name,
                expirationDate: app.expirationDate,
                isSelf: app.bundleIdentifier == StoreApp.altstoreAppID || app.resignedBundleIdentifier == Bundle.main.bundleIdentifier
            )
        }
        self.apps = mapped.sorted { lhs, rhs in
            if lhs.isSelf != rhs.isSelf { return lhs.isSelf }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    /// Nom exact du raccourci Raccourcis (iOS) que le gros bouton lance quand le VPN local est eteint.
    static let manualShortcutName = "Refresh PersoStore"
    private static let shortcutLaunchKey = "persoShortcutLaunchTime"
    private static let lastRefreshKey = "persoLastRefresh"

    var shortcutURL: URL? {
        var components = URLComponents()
        components.scheme = "shortcuts"
        components.host = "run-shortcut"
        components.queryItems = [URLQueryItem(name: "name", value: Self.manualShortcutName)]
        return components.url
    }

    func deactivate() {
        isActive = false
        defaults.set(false, forKey: "persoIsActive")
        errorText = nil
        statusText = "En veille. Tes apps restent installées jusqu'à leur date d'expiration."
    }

    /// Action du gros bouton : active si besoin, puis rafraîchit.
    /// - Tunnel WireGuard actif -> rafraîchissement direct dans l'app.
    /// - Tunnel eteint (cas normal, VPN "a la demande") -> lance le raccourci
    ///   « Refresh PersoStore » qui fait : Connecter SideStore -> Refresh All Apps -> Deconnecter.
    func triggerPrimaryAction() async {
        guard !isWorking else { return }
        if !isActive {
            isActive = true
            defaults.set(true, forKey: "persoIsActive")
        }
        UserDefaults.standard.enableEMPforWireguard = true
        errorText = nil
        loadApps()
        if tunnelReachable {
            await refreshAll()
        } else {
            launchManualShortcut()
        }
    }

    private func launchManualShortcut() {
        guard let url = shortcutURL else { return }
        statusText = "Lancement du raccourci « \(Self.manualShortcutName) » : VPN → rafraîchissement → VPN."
        defaults.set(Date().timeIntervalSince1970, forKey: Self.shortcutLaunchKey)
        UIApplication.shared.open(url, options: [:]) { success in
            guard !success else { return }
            Task { @MainActor in
                self.errorText = "Impossible d'ouvrir le raccourci « \(Self.manualShortcutName) ». Vérifie qu'il existe dans l'app Raccourcis (étapes ci-dessous)."
                self.statusText = ""
            }
        }
    }

    func handleForeground() {
        loadApps()

        // Retour du raccourci manuel : on verifie si les dates de signature ont ete mises a jour.
        let shortcutLaunch = defaults.double(forKey: Self.shortcutLaunchKey)
        if shortcutLaunch > 0, Date().timeIntervalSince1970 - shortcutLaunch < 600 {
            defaults.removeObject(forKey: Self.shortcutLaunchKey)
            let newestRefresh = fetchInstalledApps().map { $0.refreshedDate }.max()
            if let newestRefresh = newestRefresh, newestRefresh.timeIntervalSince1970 >= shortcutLaunch - 5 {
                defaults.set(Date().timeIntervalSince1970, forKey: Self.lastRefreshKey)
                statusText = "Rafraîchissement terminé ✅"
            } else {
                statusText = "Retour du raccourci : vérifie les dates ci-dessous."
            }
            errorText = nil
            return
        }

        guard isActive else { return }
        guard tunnelReachable else {
            if !isWorking {
                statusText = "VPN local en veille — il s'allume uniquement pour rafraîchir."
            }
            return
        }
        let last = defaults.double(forKey: Self.lastRefreshKey)
        let now = Date().timeIntervalSince1970
        let stale = last == 0 || (now - last) > 6 * 3600
        let expiringSoon = apps.contains { $0.expirationDate.timeIntervalSinceNow < 2 * 24 * 3600 }
        if !isWorking && (stale || expiringSoon) {
            Task { await refreshAll() }
        }
    }

    func refreshAll() async {
        guard !isWorking else { return }
        guard DatabaseManager.shared.isStarted else {
            errorText = "Base de données en cours de démarrage, réessaie dans un instant."
            return
        }
        let installed = fetchInstalledApps()
        guard !installed.isEmpty else {
            statusText = "Aucune app à rafraîchir."
            return
        }
        isWorking = true
        errorText = nil
        statusText = "Activation en cours…"
        // PersoStore : garde-fou anti-chargement infini. Si le pipeline n'appelle jamais son
        // completionHandler (reseau Apple bloque, renouvellement de session coince...), on rend
        // la main au bout de 180 s avec un message clair au lieu de tourner indefiniment.
        let results: [String: Result<InstalledApp, Error>]? = await withCheckedContinuation { continuation in
            let gate = PersoContinuationGate(continuation)
            let group = AppManager.shared.refresh(installed, presentingViewController: nil)
            group.completionHandler = { results in gate.resume(results) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 180) { gate.resume(nil) }
        }
        isWorking = false
        loadApps()
        guard let results = results else {
            statusText = "Délai dépassé."
            errorText = "Apple n'a pas répondu à temps (souvent un rate-limit 503). Attends 10 à 30 minutes avant de réessayer."
            return
        }
        var failures: [String] = []
        for (bundleID, result) in results {
            if case .failure(let error) = result {
                if error is CancellationError { continue }
                failures.append("\(bundleID) : \(error.localizedDescription)")
            }
        }
        defaults.set(Date().timeIntervalSince1970, forKey: Self.lastRefreshKey)
        if failures.isEmpty {
            statusText = "Tout est activé et à jour."
        } else {
            statusText = "Terminé avec des erreurs."
            errorText = failures.joined(separator: "\n")
        }
    }
}

/// Ne laisse resumer la continuation qu'une seule fois (completion du refresh OU delai max).
private final class PersoContinuationGate<T> {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?

    init(_ continuation: CheckedContinuation<T, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: T) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}

@MainActor
struct PersoHomeView: View {
    @StateObject private var model = PersoHomeModel()
    @ObservedObject private var connection = ConnectionConfig.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var showSettings = false

    private var tunnelUp: Bool {
        connection.tunnelPeerReachable || connection.overrideTunnelPeerReachable
    }

    var body: some View {
        ZStack {
            Color(UIColor.systemGroupedBackground).ignoresSafeArea()
            ScrollView {
                VStack(spacing: 18) {
                    header
                    powerButton
                    if model.isActive && !model.isWorking {
                        SwiftUI.Button("Mettre en pause") { model.deactivate() }
                            .font(.footnote.weight(.semibold))
                            .foregroundColor(.secondary)
                    }
                    if !tunnelUp {
                        tunnelHelpCard
                    }
                    statusCard
                    appsSection
                    footer
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 32)
            }
        }
        .sheet(isPresented: $showSettings) {
            PersoSettingsSheet(isPresented: $showSettings)
        }
        .onAppear { model.handleForeground() }
        .onChange(of: scenePhase) { phase in
            if phase == .active { model.handleForeground() }
        }
        .onChange(of: showSettings) { showing in
            if !showing { model.handleForeground() }
        }
        .onReceive(connection.$tunnelPeerReachable) { _ in
            if scenePhase == .active { model.handleForeground() }
        }
        .onReceive(connection.$overrideTunnelPeerReachable) { _ in
            if scenePhase == .active { model.handleForeground() }
        }
    }

    // MARK: En-tete

    private var header: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 2) {
                Text("PersoStore")
                    .font(.system(size: 32, weight: .heavy, design: .rounded))
                Text("Ta boutique personnelle, en un bouton")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            Spacer()
            SwiftUI.Button {
                showSettings = true
            } label: {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundColor(.blue)
                    .frame(width: 44, height: 44)
                    .background(Color(UIColor.secondarySystemGroupedBackground))
                    .clipShape(Circle())
            }
            .accessibilityLabel("Réglages")
        }
        .padding(.top, 4)
    }

    // MARK: Gros bouton ON / OFF

    private var powerButton: some View {
        SwiftUI.Button {
            Task { await model.triggerPrimaryAction() }
        } label: {
            VStack(spacing: 10) {
                if model.isWorking {
                    ProgressView()
                        .progressViewStyle(CircularProgressViewStyle(tint: .white))
                        .scaleEffect(1.6)
                        .frame(height: 64)
                } else {
                    Image(systemName: model.isActive ? "checkmark.circle.fill" : "power")
                        .font(.system(size: 58, weight: .bold))
                        .frame(height: 64)
                }
                Text(model.isActive ? "ACTIVÉ" : "DÉSACTIVÉ")
                    .font(.system(size: 36, weight: .heavy, design: .rounded))
                Text(model.isWorking ? "Rafraîchissement en cours…" : (model.isActive ? "Appuie pour rafraîchir" : "Appuie pour activer"))
                    .font(.subheadline.weight(.semibold))
                    .opacity(0.92)
            }
            .foregroundColor(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 30)
            .background(
                RoundedRectangle(cornerRadius: 30, style: .continuous)
                    .fill(
                        LinearGradient(
                            gradient: Gradient(colors: model.isActive
                                ? [Color(red: 0.10, green: 0.72, blue: 0.45), Color(red: 0.05, green: 0.52, blue: 0.50)]
                                : [Color(red: 0.16, green: 0.42, blue: 0.98), Color(red: 0.33, green: 0.22, blue: 0.85)]),
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
            )
            .shadow(color: (model.isActive ? Color.green : Color.blue).opacity(0.30), radius: 16, x: 0, y: 8)
        }
        .buttonStyle(.plain)
        .disabled(model.isWorking)
    }

    // MARK: Aide tunnel local

    private var tunnelHelpCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("VPN local en veille (normal)", systemImage: "moon.fill")
                .font(.headline)
                .foregroundColor(.blue)
            Text("Le tunnel WireGuard « SideStore » ne s'allume que pendant le rafraîchissement. Le gros bouton lance le raccourci « Refresh PersoStore » qui fait tout en une fois : VPN → refresh → VPN off.")
                .font(.footnote)
                .foregroundColor(.secondary)
            Text("À créer une fois dans l'app Raccourcis :")
                .font(.footnote.weight(.semibold))
            helpLine("1", "Définir VPN → SideStore → Connecter")
            helpLine("2", "Attendre 5 secondes, puis action « Refresh All Apps » (PersoStore)")
            helpLine("3", "Attendre 2 secondes, puis Définir VPN → SideStore → Déconnecter")
        }
        .persoCardStyle()
    }

    private func helpLine(_ number: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(number)
                .font(.caption.weight(.bold))
                .foregroundColor(.white)
                .frame(width: 20, height: 20)
                .background(Color.blue)
                .clipShape(Circle())
            Text(text)
                .font(.footnote)
                .foregroundColor(.primary)
            Spacer(minLength: 0)
        }
    }

    // MARK: Statut

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(tunnelUp ? Color.green : Color.blue)
                    .frame(width: 10, height: 10)
                Text(tunnelUp ? "Tunnel local actif" : "VPN local en veille")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(model.authenticated ? "Apple ID connecté" : "Apple ID non connecté")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(model.authenticated ? Color.green : Color.orange)
            }
            if !model.statusText.isEmpty {
                Text(model.statusText)
                    .font(.subheadline)
                    .foregroundColor(.primary)
            }
            if let error = model.errorText, !error.isEmpty {
                Text(error)
                    .font(.caption)
                    .foregroundColor(.red)
            }
            if !model.authenticated {
                SwiftUI.Button("Ouvrir les réglages pour se connecter") {
                    showSettings = true
                }
                .font(.footnote.weight(.semibold))
            }
        }
        .persoCardStyle()
    }

    // MARK: Mes apps

    private var appsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Mes apps")
                .font(.headline)
                .padding(.leading, 4)
            if model.apps.isEmpty {
                Text("Aucune app gérée pour l'instant.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .persoCardStyle()
            } else {
                ForEach(model.apps) { app in
                    appRow(app)
                }
            }
        }
    }

    private func appRow(_ app: PersoAppStatus) -> some View {
        let calendar = Calendar.current
        let days = max(0, calendar.dateComponents([.day], from: calendar.startOfDay(for: Date()), to: calendar.startOfDay(for: app.expirationDate)).day ?? 0)
        let badgeColor: Color = days <= 1 ? .red : (days <= 3 ? .orange : .green)
        return HStack(spacing: 12) {
            Image(systemName: app.isSelf ? "arrow.triangle.2.circlepath.circle.fill" : "shippingbox.fill")
                .font(.system(size: 24, weight: .semibold))
                .foregroundColor(.blue)
                .frame(width: 42, height: 42)
                .background(Color.blue.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(app.name)
                    .font(.subheadline.weight(.bold))
                Text("Signée jusqu'au \(formattedDate(app.expirationDate))")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer(minLength: 6)
            Text("\(days) j")
                .font(.subheadline.weight(.heavy))
                .foregroundColor(badgeColor)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(badgeColor.opacity(0.14))
                .clipShape(Capsule())
        }
        .persoCardStyle()
    }

    private func formattedDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "fr_FR")
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    private var footer: some View {
        Text("Le VPN local ne s'allume que pour rafraîchir (raccourci « Refresh PersoStore » ou automatisation 2×/semaine). Proton VPN reste utilisable librement le reste du temps.")
            .font(.caption)
            .foregroundColor(.secondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 6)
    }
}

// MARK: - Reglages (onglets avances caches)

struct PersoSettingsSheet: View {
    @Binding var isPresented: Bool
    @State private var tab = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Réglages")
                    .font(.headline)
                Spacer()
                SwiftUI.Button("Fermer") { isPresented = false }
                    .font(.subheadline.weight(.semibold))
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 10)
            Picker("", selection: $tab) {
                Text("Réglages").tag(0)
                Text("Mes apps (avancé)").tag(1)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 20)
            .padding(.bottom, 10)
            Divider()
            if tab == 0 {
                PersoSettingsViewControllerRepresentable()
            } else {
                PersoAdvancedAppsRepresentable()
            }
        }
    }
}

struct PersoSettingsViewControllerRepresentable: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController {
        let storyboard = UIStoryboard(name: "Settings", bundle: nil)
        return storyboard.instantiateInitialViewController() ?? UIViewController()
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {}
}

struct PersoAdvancedAppsRepresentable: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController {
        let storyboard = UIStoryboard(name: "Main", bundle: nil)
        return storyboard.instantiateViewController(withIdentifier: "tabBarController")
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {}
}

private extension View {
    func persoCardStyle() -> some View {
        self
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(UIColor.secondarySystemGroupedBackground))
            .cornerRadius(20)
    }
}
