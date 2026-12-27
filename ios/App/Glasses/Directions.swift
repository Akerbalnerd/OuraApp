import CoreLocation
import MapKit
import Observation
import SwiftUI

/// A route as the screens and the navigator need it.
struct Route {
    struct Step {
        let instruction: String
        let distance: Double
        let path: [CLLocationCoordinate2D]
    }

    let distance: Double
    let duration: TimeInterval
    let steps: [Step]

    var path: [CLLocationCoordinate2D] { steps.flatMap(\.path) }
}

extension Route {
    init(_ route: MKRoute) {
        self.init(distance: route.distance, duration: route.expectedTravelTime, steps: route.steps.map {
            Step(instruction: $0.instructions, distance: $0.distance, path: $0.polyline.coordinates)
        })
    }

    /// From Apple's old campus to the visitor centre of the new one, as Apple Maps gave it, with
    /// fewer points.
    static let sample: Route = {
        func step(_ instruction: String, _ distance: Double, _ path: [(Double, Double)]) -> Step {
            Step(instruction: instruction, distance: distance, path: path.map {
                CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1)
            })
        }
        let steps = [
            step("Proceed to the route", 0, [(37.331629, -122.029674)]),
            step("Take a left onto Mariani Ave", 124, [(37.331629, -122.029674), (37.330529, -122.029665)]),
            step("Take a slight right turn onto the path", 70, [
                (37.330529, -122.029665), (37.330528, -122.029136), (37.330549, -122.02891),
            ]),
            step("Continue onto Merritt Dr", 76, [
                (37.330549, -122.02891), (37.330439, -122.028732), (37.330296, -122.028547), (37.330252, -122.028104),
            ]),
            step("Take a left onto Orange Tree Ln", 264, [(37.330252, -122.028104), (37.330247, -122.025165)]),
            step("Take a left onto N Blaney Ave", 296, [
                (37.330247, -122.025165), (37.331284, -122.025166), (37.331424, -122.025042), (37.331433, -122.023224),
            ]),
            step("Take a right onto E Homestead Rd", 701, [
                (37.331433, -122.023224), (37.332719, -122.023547), (37.333621, -122.023646),
                (37.335079, -122.02364), (37.336322, -122.023282), (37.337665, -122.023301),
            ]),
            step("Take a slight right turn onto N Tantau Ave", 1587, [
                (37.337665, -122.023301), (37.337702, -122.016459), (37.337579, -122.013874), (37.337601, -122.005546),
            ]),
            step("Take a left", 477, [
                (37.337601, -122.005546), (37.335789, -122.005298), (37.334026, -122.005275), (37.333574, -122.005264),
            ]),
            step("The destination is on your right", 108, [(37.333574, -122.005264), (37.332699, -122.005147)]),
        ]
        return Route(distance: steps.map(\.distance).reduce(0, +), duration: 3000, steps: steps)
    }()
}

/// Finds a route with Apple Maps' data and follows it on the glasses.
@MainActor @Observable
final class Directions: NSObject {
    private(set) var position: CLLocation?
    private(set) var isDenied = false
    private(set) var places: [MKMapItem] = []
    private(set) var destination: MKMapItem?
    private(set) var route: Route?
    private(set) var isSearching = false
    private(set) var isFinding = false
    private(set) var isRunning = false
    private(set) var isHidden = false
    private(set) var hasArrived = false
    private(set) var problem: String?
    var isCycling = false
    /// Finds a recorded route without asking Apple Maps.
    @ObservationIgnored var isSimulated = false
    /// Called a while after arriving, when there is nothing left to show.
    @ObservationIgnored var onFinish: (() -> Void)?

    @ObservationIgnored private let glasses: FrameGlasses
    @ObservationIgnored private let manager = CLLocationManager()
    @ObservationIgnored private var follower: Navigator?
    @ObservationIgnored private var background: CLBackgroundActivitySession?
    @ObservationIgnored private var lastRoute = Date.distantPast
    @ObservationIgnored private var watchdog: Task<Void, Never>?

    static var canCycle: Bool {
        if #available(iOS 26, *) { true } else { false }
    }

    init(glasses: FrameGlasses) {
        self.glasses = glasses
        super.init()
        manager.delegate = self
        manager.activityType = .otherNavigation
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.pausesLocationUpdatesAutomatically = false
    }

    func locate() {
        manager.requestWhenInUseAuthorization()
        manager.startUpdatingLocation()
    }

    func stopLocating() {
        if !isRunning { manager.stopUpdatingLocation() }
    }

    func search(_ text: String) async {
        guard !isSearching else { return }
        problem = nil
        if isSimulated {
            let end = Route.sample.path.last ?? CLLocationCoordinate2D()
            let place = MKMapItem(placemark: MKPlacemark(coordinate: end))
            place.name = "Apple Park Visitor Center"
            places = [place]
            return
        }
        isSearching = true
        defer { isSearching = false }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = text
        if let position {
            request.region = MKCoordinateRegion(
                center: position.coordinate, latitudinalMeters: 5000, longitudinalMeters: 5000)
        }
        do {
            places = try await MKLocalSearch(request: request).start().mapItems
        } catch {
            places = []
            problem = (error as? MKError)?.code == .placemarkNotFound
                ? "Nothing found for “\(text)”."
                : "Apple Maps did not answer the search. Try again in a moment. (\(error.localizedDescription))"
        }
    }

    func choose(_ place: MKMapItem) async {
        destination = place
        await findRoute()
    }

    func forget() {
        stop()
        destination = nil
        route = nil
        follower = nil
    }

    func findRoute() async {
        guard let destination, !isFinding else { return }
        isFinding = true
        defer { isFinding = false }
        problem = nil
        lastRoute = .now
        let request = MKDirections.Request()
        request.source = position.map { MKMapItem(placemark: MKPlacemark(coordinate: $0.coordinate)) }
            ?? .forCurrentLocation()
        request.destination = destination
        request.transportType = .walking
        if #available(iOS 26, *), isCycling { request.transportType = .cycling }
        do {
            let found = isSimulated ? .sample : try await MKDirections(request: request).calculate().routes.first.map(Route.init)
            // Meanwhile something else may have been chosen.
            guard destination == self.destination else { return }
            route = found
            let steps = found?.steps.map { step in
                RouteStep(instruction: step.instruction, path: step.path.map {
                    GeoPoint(latitude: $0.latitude, longitude: $0.longitude)
                })
            } ?? []
            follower = navigator(steps: steps, arrival: "Arrive at \(destination.name ?? "your destination")")
            if follower == nil { problem = "There is no route to follow." }
        } catch {
            // On the way, the old route is better than none.
            if !isRunning {
                route = nil
                follower = nil
            }
            problem = "No route found. \(error.localizedDescription)"
        }
        if let position { follow(position) }
    }

    func start() {
        guard follower != nil else { return }
        isRunning = true
        isHidden = false
        hasArrived = false
        // Goes on with the iPhone locked. iOS shows that the location is in use.
        manager.allowsBackgroundLocationUpdates = true
        manager.startUpdatingLocation()
        background = CLBackgroundActivitySession()
        if let position { follow(position) }
        watchdog = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled, isRunning, !hasArrived else { return }
                let age = -(position?.timestamp.timeIntervalSinceNow ?? -60)
                // Starting again asks for a new position, also from someone who stands still.
                if age > 15 {
                    manager.stopUpdatingLocation()
                    manager.startUpdatingLocation()
                }
                // Better no directions than old ones.
                if age > 30 { show(messagePage(message: "Waiting for GPS")) }
            }
        }
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        watchdog?.cancel()
        background?.invalidate()
        background = nil
        manager.allowsBackgroundLocationUpdates = false
        manager.stopUpdatingLocation()
        glasses.show(FrameGlasses.blank)
    }

    func toggleHidden() {
        guard isRunning else { return }
        isHidden.toggle()
        if isHidden { glasses.show(FrameGlasses.blank) } else if let position { follow(position) }
    }

    private func show(_ page: FramePage) {
        if !isHidden { glasses.show(page) }
    }

    private func follow(_ position: CLLocation) {
        guard isRunning, !hasArrived, let follower else { return }
        let guidance = follower.update(
            position: GeoPoint(latitude: position.coordinate.latitude, longitude: position.coordinate.longitude),
            accuracy: position.horizontalAccuracy)
        if guidance.arrived {
            hasArrived = true
            show(messagePage(message: "You have arrived."))
            watchdog?.cancel()
            watchdog = Task {
                try? await Task.sleep(for: .seconds(15))
                if !Task.isCancelled { onFinish?() }
            }
            return
        }
        if guidance.offRoute {
            show(messagePage(message: "Off the route. Finding a new one."))
            if !isFinding, lastRoute.timeIntervalSinceNow < -15 { Task { await findRoute() } }
            return
        }
        show(navigationPage(guidance: guidance, metric: Self.isMetric))
    }

    static var isMetric: Bool { Locale.current.measurementSystem == .metric }
}

extension Directions: CLLocationManagerDelegate {
    // On the main thread, because the manager was made there.
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        MainActor.assumeIsolated {
            guard let last = locations.last, last.horizontalAccuracy >= 0, last.horizontalAccuracy < 100 else { return }
            position = last
            follow(last)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        MainActor.assumeIsolated {
            isDenied = manager.authorizationStatus == .denied || manager.authorizationStatus == .restricted
        }
    }
}

private extension MKPolyline {
    var coordinates: [CLLocationCoordinate2D] {
        var coordinates = [CLLocationCoordinate2D](repeating: CLLocationCoordinate2D(), count: pointCount)
        getCoordinates(&coordinates, range: NSRange(location: 0, length: pointCount))
        return coordinates
    }
}

struct DirectionsView: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""

    var body: some View {
        let directions = model.directions
        List {
            if directions.isDenied {
                Text("This app may not use your location. You can allow it in Settings.")
            }
            if let destination = directions.destination {
                RouteSection(destination: destination)
            } else {
                Section {
                    TextField("Where to?", text: $query)
                        .submitLabel(.search)
                        .autocorrectionDisabled()
                        .onSubmit { Task { await directions.search(query) } }
                    if directions.isSearching {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Searching…").foregroundStyle(.secondary)
                        }
                    }
                    ForEach(directions.places, id: \.self) { place in
                        Button { Task { await directions.choose(place) } } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(place.name ?? "Unnamed place").foregroundStyle(Color.primary)
                                Text(place.placemark.title ?? "").font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityIdentifier("place")
                    }
                } footer: {
                    Text("Searches and routes come from Apple Maps, so Apple receives them together with your position.")
                }
            }
            if let problem = directions.problem {
                Text(problem).foregroundStyle(.secondary)
            }
            GlassesSection(controls: "Double tap the ring, or tap the glasses, to hide the directions and bring them back.")
        }
        .navigationTitle("Directions")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { directions.locate() }
        .onDisappear { directions.stopLocating() }
    }
}

private struct RouteSection: View {
    let destination: MKMapItem
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var directions = model.directions
        Section(destination.name ?? "Your destination") {
            if directions.isRunning {
                GlassesPreview(page: model.glasses.page).listRowInsets(EdgeInsets())
            }
            if let route = directions.route {
                Map {
                    MapPolyline(coordinates: route.path).stroke(.blue, lineWidth: 5)
                    Marker(item: destination)
                    UserAnnotation()
                }
                .frame(height: 220)
                .listRowInsets(EdgeInsets())
                LabeledContent(
                    distance(meters: route.distance, metric: Directions.isMetric),
                    value: Format.duration(Int64(route.duration)))
            } else if directions.isFinding {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("Finding a route…").foregroundStyle(.secondary)
                }
            }
            if directions.isRunning {
                Button("Stop", role: .destructive) { model.stopGlasses() }.frame(maxWidth: .infinity)
            } else {
                if Directions.canCycle {
                    Picker("Travel", selection: $directions.isCycling) {
                        Text("Walk").tag(false)
                        Text("Cycle").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: directions.isCycling) { Task { await directions.findRoute() } }
                }
                Button("Start") { model.startDirections() }
                    .frame(maxWidth: .infinity)
                    .disabled(directions.route == nil || directions.isFinding)
                Button("Choose another place") { directions.forget() }
            }
        }
        if let route = directions.route {
            Section {
                DisclosureGroup("All steps") {
                    ForEach(Array(route.steps.filter { !$0.instruction.isEmpty }.enumerated()), id: \.offset) { _, step in
                        LabeledContent(step.instruction, value: distance(meters: step.distance, metric: Directions.isMetric))
                    }
                }
            } footer: {
                Text("Only glance at the display while you move. The route can be wrong or out of date, so follow the signs and the traffic.")
            }
        }
    }
}
