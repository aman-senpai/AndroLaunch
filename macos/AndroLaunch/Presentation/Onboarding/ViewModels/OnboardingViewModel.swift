//
//  OnboardingViewModel.swift
//  AndroLaunch
//

import Combine
import Foundation

// MARK: - Phase

enum OnboardingPhase: Int, CaseIterable {
    case welcome = 0
    case dependencyCheck = 1
    case completion = 2
}

// MARK: - ViewModel

final class OnboardingViewModel: ObservableObject {

    // MARK: - Published State

    @Published var currentPhase: OnboardingPhase = .welcome
    @Published var adbStatus: DependencyStatus = .checking
    @Published var scrcpyStatus: DependencyStatus = .checking
    @Published var isHomebrewAvailable: Bool = false
    @Published var canProceedFromDependencyCheck: Bool = false
    @Published var isSkippedADB: Bool = false
    @Published var isSkippedScrcpy: Bool = false
    @Published var isDismissing: Bool = false

    // MARK: - Dependencies

    private let adbService: any ADBServiceProtocol
    private let homebrewService: any HomebrewServiceProtocol

    // MARK: - Dismiss

    var dismissHandler: (() -> Void)?

    private var cancellables = Set<AnyCancellable>()

    // MARK: - Init

    init(
        adbService: any ADBServiceProtocol,
        homebrewService: any HomebrewServiceProtocol
    ) {
        self.adbService = adbService
        self.homebrewService = homebrewService
    }

    // MARK: - Phase Navigation

    func proceedToDependencyCheck() {
        currentPhase = .dependencyCheck
        beginDependencyCheck()
    }

    // MARK: - Dependency Checking

    func beginDependencyCheck() {
        isHomebrewAvailable = homebrewService.checkHomebrewAvailability()

        // Check ADB
        if let path = adbService.detectADBPath() {
            adbStatus = .found(path: path)
        } else {
            adbStatus = .notFound
        }

        // The mirror engine is linked into the app; report it ready once the
        // in-process adb backend is present. No scrcpy executable is checked.
        scrcpyStatus = AdbBridge.isLinked ? .found(path: "Embedded mirror engine") : .notFound

        updateCanProceed()
    }

    private func updateCanProceed() {
        canProceedFromDependencyCheck = adbStatus.isResolved && scrcpyStatus.isResolved

        // Auto-advance if both already installed
        if adbStatus.isInstalled && scrcpyStatus.isInstalled {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self = self, self.currentPhase == .dependencyCheck else { return }
                self.goToCompletion()
            }
        }
    }

    // MARK: - Install Actions

    func installADB() {
        adbStatus = .installing(phase: "Preparing...")
        performInstall(formula: "android-platform-tools", dependencyID: "adb") { [weak self] path in
            self?.adbStatus = .installed(path: path)
            self?.updateCanProceed()
        } onFail: { [weak self] error in
            self?.adbStatus = .failed(error: error)
            self?.updateCanProceed()
        }
    }

    func installScrcpy() {
        // The engine is already linked; re-check instead of installing a tool.
        scrcpyStatus = AdbBridge.isLinked ? .found(path: "Embedded mirror engine") : .failed(error: "The embedded mirror engine is unavailable in this build.")
        updateCanProceed()
    }

    private func performInstall(
        formula: String,
        dependencyID: String,
        onComplete: @escaping (String) -> Void,
        onFail: @escaping (String) -> Void
    ) {
        homebrewService.installFormula(formula)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] event in
                switch event {
                case .progress(let phase, _):
                    switch dependencyID {
                    case "adb": self?.adbStatus = .installing(phase: phase)
                    case "scrcpy": self?.scrcpyStatus = .installing(phase: phase)
                    default: break
                    }
                case .completed(let path):
                    onComplete(path)
                case .failed(let error):
                    onFail(error)
                }
            }
            .store(in: &cancellables)
    }

    // MARK: - Skip Actions

    func skipADBInstallation() {
        isSkippedADB = true
        adbStatus = .notFound
        updateCanProceed()
    }

    func skipScrcpyInstallation() {
        isSkippedScrcpy = true
        scrcpyStatus = .notFound
        updateCanProceed()
    }

    // MARK: - Phase Transitions

    func goToCompletion() {
        currentPhase = .completion
    }

    func completeOnboarding() {
        isDismissing = true
        UserDefaults.standard.set(true, forKey: "hasCompletedOnboarding")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.dismissHandler?()
        }
    }

    // MARK: - Summary

    var summaryItems: [(icon: String, text: String, success: Bool)] {
        var items: [(String, String, Bool)] = []

        switch adbStatus {
        case .found(let path):
            if path == AppConstants.embeddedADBLabel {
                items.append(
                    ("checkmark.circle.fill", "Embedded adb is ready for device connections", true))
            } else {
                items.append(("checkmark.circle.fill", "ADB is ready for device connections", true))
            }
        case .installed(let path):
            if path == AppConstants.embeddedADBLabel {
                items.append(
                    ("checkmark.circle.fill", "Embedded adb is ready for device connections", true))
            } else {
                items.append(("checkmark.circle.fill", "ADB installed for device connections", true))
            }
        case .notFound:
            items.append(("minus.circle.fill", "ADB not installed — device actions unavailable", false))
        case .failed(let error):
            items.append(("xmark.circle.fill", "ADB: \(error)", false))
        case .checking, .installing:
            break
        }

        switch scrcpyStatus {
        case .found:
            items.append(("checkmark.circle.fill", "Embedded mirror engine is ready for screen mirroring", true))
        case .installed:
            items.append(("checkmark.circle.fill", "Embedded mirror engine is ready for screen mirroring", true))
        case .notFound:
            items.append(("minus.circle.fill", "Embedded mirror engine unavailable — mirroring unavailable", false))
        case .failed(let error):
            items.append(("xmark.circle.fill", "Mirror engine: \(error)", false))
        case .checking, .installing:
            break
        }

        return items
    }

    var allDependenciesReady: Bool {
        return adbStatus.isInstalled && scrcpyStatus.isInstalled
    }

}
