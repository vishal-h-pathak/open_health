import SwiftUI
import HealthKit

private struct EditableProfile {
    var sex: String
    var age: Double
    var heightCm: Double
    var weightKg: Double
    var ringSize: Double
    var daytimeStart: Date
    var daytimeEnd: Date

    init(_ profile: Profile?) {
        sex = profile?.sex ?? "M"
        age = profile?.age ?? 30
        heightCm = (profile?.height_m ?? 1.78) * 100
        weightKg = profile?.weight_kg ?? 75
        ringSize = profile?.ring_size ?? 10
        daytimeStart = Self.time(profile?.daytime_start_hour ?? 5)
        daytimeEnd = Self.time(profile?.daytime_end_hour ?? 22)
    }

    private static func time(_ hour: Double) -> Date {
        let minute = Int((hour * 60).rounded())
        return Calendar.current.date(bySettingHour: minute / 60, minute: minute % 60, second: 0, of: Date()) ?? Date()
    }

    static func hour(_ date: Date) -> Double {
        let clock = Calendar.current.dateComponents([.hour, .minute], from: date)
        return Double(clock.hour ?? 0) + Double(clock.minute ?? 0) / 60
    }

    var validDaytime: Bool { Self.hour(daytimeStart) != Self.hour(daytimeEnd) }
}

private enum ProfileStore {
    static var url: URL { DB.url.deletingLastPathComponent().appendingPathComponent("profile.json") }

    static func save(_ p: EditableProfile) throws {
        let object: [String: Any] = [
            "sex": p.sex, "age": p.age, "height_m": p.heightCm / 100,
            "weight_kg": p.weightKg, "ring_size": p.ringSize,
            "daytime_start_hour": EditableProfile.hour(p.daytimeStart),
            "daytime_end_hour": EditableProfile.hour(p.daytimeEnd),
        ]
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url, options: .atomic)
    }
}

private struct HealthProfile {
    var sex: String?
    var age: Double?
    var heightCm: Double?
    var weightKg: Double?
}

private enum HealthProfileImporter {
    static func load(completion: @escaping (Result<HealthProfile, Error>) -> Void) {
        guard HKHealthStore.isHealthDataAvailable() else {
            completion(.failure(NSError(domain: "open_oura", code: 1,
                                        userInfo: [NSLocalizedDescriptionKey: "Apple Health is unavailable on this device."])))
            return
        }
        let store = HKHealthStore()
        let dob = HKObjectType.characteristicType(forIdentifier: .dateOfBirth)!
        let biologicalSex = HKObjectType.characteristicType(forIdentifier: .biologicalSex)!
        let height = HKObjectType.quantityType(forIdentifier: .height)!
        let mass = HKObjectType.quantityType(forIdentifier: .bodyMass)!
        let read: Set<HKObjectType> = [dob, biologicalSex, height, mass]
        store.requestAuthorization(toShare: [], read: read) { granted, error in
            if let error { DispatchQueue.main.async { completion(.failure(error)) }; return }
            guard granted else {
                let e = NSError(domain: "open_oura", code: 2,
                                userInfo: [NSLocalizedDescriptionKey: "Apple Health access was not granted."])
                DispatchQueue.main.async { completion(.failure(e)) }
                return
            }

            var result = HealthProfile()
            if let birth = try? store.dateOfBirthComponents().date {
                result.age = Double(Calendar.current.dateComponents([.year], from: birth, to: Date()).year ?? 0)
            }
            if let value = try? store.biologicalSex().biologicalSex {
                switch value {
                case .female: result.sex = "F"
                case .male: result.sex = "M"
                case .other: result.sex = "O"
                default: break
                }
            }

            let group = DispatchGroup()
            func latest(_ type: HKQuantityType, unit: HKUnit, assign: @escaping (Double) -> Void) {
                group.enter()
                let sort = NSSortDescriptor(key: HKSampleSortIdentifierEndDate, ascending: false)
                let query = HKSampleQuery(sampleType: type, predicate: nil, limit: 1,
                                          sortDescriptors: [sort]) { _, samples, _ in
                    if let sample = samples?.first as? HKQuantitySample {
                        assign(sample.quantity.doubleValue(for: unit))
                    }
                    group.leave()
                }
                store.execute(query)
            }
            latest(height, unit: .meterUnit(with: .centi)) { result.heightCm = $0 }
            latest(mass, unit: .gramUnit(with: .kilo)) { result.weightKg = $0 }
            group.notify(queue: .main) { completion(.success(result)) }
        }
    }
}

struct ProfileSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var profile: EditableProfile
    @State private var importing = false
    @State private var message: String?
    @ObservedObject private var health = HealthExport.shared
    @ObservedObject private var refresh = BackgroundRingSync.shared
    let onSaved: () -> Void

    init(profile: Profile?, onSaved: @escaping () -> Void) {
        _profile = State(initialValue: EditableProfile(profile))
        self.onSaved = onSaved
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Biological sex", selection: $profile.sex) {
                        Text("Female").tag("F")
                        Text("Male").tag("M")
                        Text("Other").tag("O")
                    }
                    TextField("Age", value: $profile.age, format: .number.precision(.fractionLength(0...1)))
                        .keyboardType(.decimalPad)
                    TextField("Height (cm)", value: $profile.heightCm, format: .number.precision(.fractionLength(0...1)))
                        .keyboardType(.decimalPad)
                    TextField("Weight (kg)", value: $profile.weightKg, format: .number.precision(.fractionLength(0...1)))
                        .keyboardType(.decimalPad)
                    TextField("Ring size", value: $profile.ringSize, format: .number.precision(.fractionLength(0...1)))
                        .keyboardType(.decimalPad)
                } header: {
                    Text("Your data")
                } footer: {
                    Text("Stored only on this iPhone and used by the cardiovascular and activity calculations.")
                }

                Section {
                    DatePicker("Daytime starts", selection: $profile.daytimeStart, displayedComponents: .hourAndMinute)
                    DatePicker("Daytime ends", selection: $profile.daytimeEnd, displayedComponents: .hourAndMinute)
                } header: {
                    Text("Sleep schedule")
                } footer: {
                    if profile.validDaytime {
                        Text("The app counts extra sleep within these hours as a nap. For shift work, your day can cross midnight.")
                    } else {
                        Text("Choose different start and end times.")
                    }
                }

                Section {
                    Button {
                        importing = true; message = nil
                        HealthProfileImporter.load { result in
                            importing = false
                            switch result {
                            case .success(let health):
                                if let v = health.sex { profile.sex = v }
                                if let v = health.age, v > 0 { profile.age = v }
                                if let v = health.heightCm { profile.heightCm = v }
                                if let v = health.weightKg { profile.weightKg = v }
                                message = "Imported available values from Apple Health."
                            case .failure(let error): message = error.localizedDescription
                            }
                        }
                    } label: {
                        HStack {
                            Label("Import from Apple Health", systemImage: "heart.text.square")
                            Spacer()
                            if importing { ProgressView() }
                        }
                    }
                    .disabled(importing)
                    if let message { Text(message).font(.footnote).foregroundStyle(Obs.ink2) }
                }

                Section {
                    Toggle("Background sync", isOn: Binding(
                        get: { refresh.enabled }, set: { refresh.setEnabled($0) }
                    ))
                    if refresh.enabled {
                        Toggle("Extra sync while charging overnight", isOn: Binding(
                            get: { refresh.overnightEnabled }, set: { refresh.setOvernightEnabled($0) }
                        ))
                        if refresh.overnightEnabled {
                            Text("From 22:00 to 06:00, iOS can allow extra syncs at least 45 minutes apart.")
                                .font(.footnote).foregroundStyle(Obs.ink2)
                        }
                    }
                    if let issue = refresh.issue {
                        Text(issue).font(.footnote)
                    }
                    if refresh.enabled, let next = refresh.next {
                        LabeledContent("Next attempt after", value: next.formatted(date: .abbreviated, time: .shortened))
                    }
                    if let last = refresh.lastSuccess {
                        LabeledContent("Last background sync", value: last.formatted(date: .abbreviated, time: .shortened))
                    }
                } header: {
                    Text("Ring sync")
                } footer: {
                    Text("Oura Seam requests sync at 00:00, 06:00, 12:00 and 18:00 local time. iOS can delay or skip a sync. After the first unlock, Oura Seam can use the pairing key while this iPhone is locked.")
                }

                RingSettingsSection()

                Section {
                    Toggle("Write ring data to Apple Health", isOn: Binding(
                        get: { health.enabled },
                        set: { health.setEnabled($0, summary: SummaryCache.load()) }
                    ))
                    if !health.status.isEmpty {
                        Text(health.status).font(.footnote).foregroundStyle(Obs.ink2)
                    }
                    // Shown while off too, so a failed removal can be retried.
                    Button("Remove Oura Seam samples from Health") {
                        health.removeExportedSamples()
                    }
                    .foregroundStyle(Obs.bad)
                } header: {
                    Text("Apple Health")
                } footer: {
                    Text("Choose which data to share with Apple Health. Sleep includes estimated stages when the ring lacks a full record. Blood oxygen requires direct readings and separate write access. Other data includes heart rate during sleep, HRV and resting heart rate. Workouts, steps, active calories and distance are never written. Readiness stays in Oura Seam.")
                }
            }
            .scrollContentBackground(.hidden)
            .background(Obs.canvas.ignoresSafeArea())
            .navigationTitle("profile")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        do {
                            try ProfileStore.save(profile)
                            onSaved()
                            dismiss()
                        } catch { message = "Could not save: \(error.localizedDescription)" }
                    }
                    .disabled(!profile.validDaytime)
                }
            }
        }
    }
}
