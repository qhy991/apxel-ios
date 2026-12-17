import ApxelKit
import CoreLocation
import SwiftUI

@MainActor
private final class WeatherLocation: NSObject, @preconcurrency CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var pending: CheckedContinuation<WeatherPlace, Error>?
    private var timeout: Task<Void, Never>?

    func request() async throws -> WeatherPlace {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending = continuation
                manager.delegate = self
                manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
                timeout = Task {
                    try? await Task.sleep(for: .seconds(20))
                    if !Task.isCancelled { finish(.failure(WeatherService.Failure.badLocation)) }
                }
                if manager.authorizationStatus == .notDetermined {
                    manager.requestWhenInUseAuthorization()
                } else { locationManagerDidChangeAuthorization(manager) }
            }
        } onCancel: {
            Task { @MainActor in self.finish(.failure(CancellationError())) }
        }
    }

    private func finish(_ result: Result<WeatherPlace, Error>) {
        timeout?.cancel()
        timeout = nil
        manager.delegate = nil
        manager.stopUpdatingLocation()
        pending?.resume(with: result)
        pending = nil
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways: manager.requestLocation()
        case .notDetermined: break
        default: finish(.failure(WeatherService.Failure.badLocation))
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        finish(.failure(WeatherService.Failure.badLocation))
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let fix = locations.last, fix.horizontalAccuracy >= 0,
              abs(fix.timestamp.timeIntervalSinceNow) < 900 else {
            finish(.failure(WeatherService.Failure.badLocation))
            return
        }
        finish(.success(WeatherPlace(name: word("Current location"),
            latitude: fix.coordinate.latitude, longitude: fix.coordinate.longitude)))
    }
}

struct WeatherCard: View {
    let query: WeatherQuery
    @Environment(\.openURL) private var openURL
    @Environment(\.locale) private var locale
    @AppStorage("weather.defaultCity") private var defaultCity = ""
    @AppStorage("weather.useLocation") private var defaultLocal = false
    @State private var city = ""
    @State private var error = ""
    @State private var appUnavailable = false
    @State private var opened = false
    @State private var showingForm = true
    @State private var forecast: WeatherForecast?
    @State private var place: WeatherPlace?
    @State private var taskID: UUID?
    @State private var selectedDay = 0
    @State private var choice: Choice?
    @State private var loading = false

    private enum Choice: Equatable { case city(String), nearby }
    private var name: String { city.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let forecast, let place, !showingForm, !loading {
                details(forecast, place)
            } else if loading {
                ProgressView("Checking the forecast…").frame(maxWidth: .infinity).padding()
            } else {
                form
            }
            Button(action: openWeather) {
                Label("Open Weather app", systemImage: "arrow.up.forward.app")
            }
            if appUnavailable {
                Text("Couldn’t open Weather. Check that it’s installed or use the forecast here.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .task {
            guard choice == nil else { return }
            selectedDay = query.day
            city = query.city ?? (query.local ? "" : defaultCity)
            if query.openApp {
                if !opened { openWeather() }
                return
            }
            if query.city == nil && defaultLocal {
                load(.nearby)
            } else if !name.isEmpty && name == defaultCity && !query.local {
                load(.city(name))
            }
        }
        .task(id: taskID) {
            guard let choice, taskID != nil else { return }
            let key = taskID
            defer { if key == taskID { loading = false } }
            do {
                let result: WeatherPlace
                switch choice {
                case .nearby: result = try await WeatherLocation().request()
                case .city(let city):
                    result = try await WeatherService.search(city, chinese: locale.language.languageCode?.identifier == "zh")
                }
                try Task.checkCancellation()
                let data = try await WeatherService.forecast(result)
                guard !Task.isCancelled, key == taskID else { return }
                place = result
                forecast = data
                showingForm = false
            } catch {
                guard !Task.isCancelled, key == taskID else { return }
                showingForm = true
                switch error {
                case WeatherService.Failure.cityNotFound: self.error = word("City not found. Try another name.")
                case WeatherService.Failure.badLocation: self.error = word("Location unavailable. Enter a city or check location access in Settings.")
                default: self.error = word("Forecast unavailable. Check your connection and try again.")
                }
            }
        }
    }

    private func openWeather() {
        opened = true
        if let url = URL(string: "weather://") {
            openURL(url) { ok in appUnavailable = !ok }
        }
    }

    private func load(_ selection: Choice) {
        error = ""
        loading = true
        choice = selection
        taskID = UUID()
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Weather forecast", systemImage: "cloud.sun.fill")
                .font(.title3.bold()).symbolRenderingMode(.multicolor)
            Text("Open-Meteo receives the city you confirm or approximate coordinates rounded to 0.1°. Your conversation stays on this device.")
                .font(.footnote).foregroundStyle(.secondary)
            HStack {
                TextField("City", text: $city).textFieldStyle(.roundedBorder)
                    .submitLabel(.search).onSubmit { if !name.isEmpty { load(.city(name)) } }
                Button("Check weather") { load(.city(name)) }
                    .buttonStyle(.borderedProminent).disabled(name.isEmpty)
            }
            Button { load(.nearby) } label: {
                Label("Use current location", systemImage: "location.fill")
            }
            if !error.isEmpty { Text(error).font(.subheadline).foregroundStyle(.red) }
            if !defaultCity.isEmpty || defaultLocal {
                Button("Forget weather default") {
                    defaultCity = ""
                    defaultLocal = false
                    city = ""
                }.font(.footnote)
            }
        }
        .padding().background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))
    }

    @ViewBuilder private func details(_ data: WeatherForecast, _ location: WeatherPlace) -> some View {
        let day = data.days[selectedDay]
        let now = selectedDay == 0 && !query.week
        let condition = weather(now ? data.current.weather_code : day.code)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label([location.name, location.admin1 == location.name + "市" ? nil : location.admin1, location.country].compactMap { $0 }.joined(separator: " · "),
                      systemImage: "mappin.and.ellipse").font(.headline)
                Spacer()
                Button("Change") { showingForm = true }.buttonStyle(.bordered)
            }
            Text(now ? word("Now") + " · " + data.current.time.suffix(5) : day.date)
                .font(.subheadline)
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    if now { Text(temperature(data.current.temperature_2m)).font(.system(size: 44, weight: .medium, design: .rounded)) }
                    Text(condition.0).font(.title2.bold())
                }
                Spacer()
                Image(systemName: condition.1).symbolRenderingMode(.multicolor).font(.system(size: 54))
                    .accessibilityHidden(true)
            }
            HStack {
                Text(temperature(day.low) + " – " + temperature(day.high))
                Spacer()
                if let chance = day.rain {
                    Label(word("Peak precipitation chance") + " " + String(chance) + "%", systemImage: "drop.fill")
                }
            }.font(.subheadline)
        }.padding(18).foregroundStyle(.white)
            .background(LinearGradient(colors: [Color(red: 0.1, green: 0.33, blue: 0.65), Color(red: 0.26, green: 0.25, blue: 0.63)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 22))
        VStack(spacing: 4) {
            ForEach(Array(data.days.enumerated()), id: \.element.id) { i, row in
                Button { selectedDay = i } label: {
                    HStack {
                        Text(String(row.date.suffix(5))).fontWeight(.semibold)
                        Image(systemName: weather(row.code).1).symbolRenderingMode(.monochrome)
                            .foregroundStyle(Color.apxel)
                            .frame(width: 28).accessibilityLabel(weather(row.code).0)
                        if let rain = row.rain { Text("\(rain)%").foregroundStyle(Color.blue) }
                        Spacer()
                        Text(temperature(row.low) + " – " + temperature(row.high))
                    }
                    .monospacedDigit().padding(.horizontal, 10).frame(minHeight: 44)
                    .background(Color.apxel.opacity(i == selectedDay ? 0.10 : 0), in: RoundedRectangle(cornerRadius: 12))
                }.buttonStyle(.plain)
            }
        }.padding(8).background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))
        HStack {
            Link("Open-Meteo", destination: URL(string: "https://open-meteo.com/")!)
            Text(data.timezone).foregroundStyle(.secondary)
            Spacer()
            Button { if let choice { load(choice) } } label: { Image(systemName: "arrow.clockwise") }
                .accessibilityLabel("Refresh")
        }.font(.footnote)
        if let choice {
            let saved = choice == .nearby ? defaultLocal : choice == .city(defaultCity)
            Button {
                defaultLocal = !saved && choice == .nearby
                if !saved, case .city(let city) = choice { defaultCity = city } else { defaultCity = "" }
            } label: {
                Text(saved ? word("Forget weather default") : word("Use automatically for future weather queries"))
            }.font(.subheadline)
        }
    }

    private func temperature(_ value: Double) -> String {
        (value.rounded() == 0 ? 0 : value).formatted(.number.precision(.fractionLength(0))) + "°C"
    }

    private func weather(_ code: Int) -> (String, String) {
        switch code {
        case 0: (word("Clear sky"), "sun.max.fill")
        case 1, 2: (word("Partly cloudy"), "cloud.sun.fill")
        case 3: (word("Overcast"), "cloud.fill")
        case 45, 48: (word("Fog"), "cloud.fog.fill")
        case 51...57: (word("Drizzle"), "cloud.drizzle.fill")
        case 61...67, 80...82: (word("Rain"), "cloud.rain.fill")
        case 71...77, 85, 86: (word("Snow"), "cloud.snow.fill")
        case 95...99: (word("Thunderstorms"), "cloud.bolt.rain.fill")
        default: (word("Unknown conditions"), "cloud")
        }
    }
}
