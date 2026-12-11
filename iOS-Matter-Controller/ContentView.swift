import SwiftUI
import Playgrounds

import Matter
import MatterSupport
import Foundation
import Security
import OSLog

let qrPayload: String = "MT:6FCJ142C00KA0648G00"

@Observable
class ContentViewState {
    
    var deviceAvailable: Bool = false
    var currentIpk: String = ""
    var controllerCreated: Bool = false
    var deviceController: MTRDeviceController? = nil
    var nodeID: UInt64? = nil
    let logger: Logger = Logger(subsystem: "com.andresing626.ios-matter-controller", category: "main")
    
    // MARK: - Added UI State Variables
    var occupancyValue: String = "--"
    var temperatureValue: String = "-- °C"
    var humidityValue: String = "-- %"
    
    var isLedOn: Bool = false
    
    static let shared = ContentViewState()
    
    private var cachedController: MTRDeviceController?
    
    let sharedDefaults = UserDefaults(suiteName: "group.andresing626.ios-matter-controller")
    
    func getSavedNodeID() -> UInt64? {
        if let defaults = UserDefaults(suiteName: "group.andresing626.ios-matter-controller"),
           let savedNodeID = defaults.object(forKey: "savedNodeID") as? UInt64 {
            return savedNodeID
        }
        return nil
    }
    
    private func getOrGenerateIPK() throws -> Data {
        guard let defaults = UserDefaults(suiteName: "group.andresing626.ios-matter-controller") else {
            fatalError("App Group not found")
        }
        
        let ipkKey = "matter.ipk.raw"
        
        if let existing = defaults.data(forKey: ipkKey) {
            return existing
        }
        
        var bytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw NSError(domain: "IPKError", code: 1, userInfo: nil)
        }
        
        let data = Data(bytes)
        defaults.set(data, forKey: ipkKey)
        return data
    }
    
    private func createOrLoadController() throws -> MTRDeviceController {

        if let existing = cachedController, existing.isRunning {
            print("Reusing cached controller")
            return existing
        }

        let factory = MTRDeviceControllerFactory.sharedInstance()
        let storage = MatterStorage()
        let factoryParams = MTRDeviceControllerFactoryParams(storage: storage)
        
        do {
            try factory.start(factoryParams)
        } catch {
            // Factory was already started — OK
            logger.debug("factory.start threw (likely already started): \(error)")
        }

        let ipk = try getOrGenerateIPK()
        let fabricID: NSNumber = 1

        let params = MTRDeviceControllerStartupParams(
            ipk: ipk,
            fabricID: fabricID,
            nocSigner: MyRootKeypair()
        )
        params.vendorID = NSNumber(value: 0x1384)
        
        // Try to load existing fabric; if it doesn't exist, create a new one.
        do {
            let controller = try factory.createController(onExistingFabric: params)
            logger.info("Loaded existing controller for fabric \(fabricID)")
            cachedController = controller
            return controller
        } catch {
            logger.info("No existing fabric (\(error.localizedDescription)); creating new one.")
            let controller = try factory.createController(onNewFabric: params)
            logger.info("Created new controller for fabric \(fabricID)")
            cachedController = controller
            return controller
        }
    }
    
    @MainActor
    func startMatterParing() async {
        deviceAvailable = false
        var statusMessage = "Preparing to start pairing..."
        
        let homes = [MatterAddDeviceRequest.Home(displayName: "home 1")]
        let topology = MatterAddDeviceRequest.Topology(ecosystemName: "My ecosystem", homes: homes)
        
        guard let setupPayload = MTRSetupPayload(payload: qrPayload) else {
            statusMessage = "Invalid QR code string..."
            print("Error: Invalid QR code string...")
            return
        }
        
        let request = MatterAddDeviceRequest(
            topology: topology,
            setupPayload: setupPayload
        )
        
        do {
            statusMessage = "Presenting commissioning UI..."
            print("calling to request.perform()...")
            
            let result = try await request.perform()
            deviceAvailable = true
            
            print("request.perform() returned: \(result)")
            
        } catch {
            print("error: \(error.localizedDescription)")
        }
    }
    
    func readSensors() {
        do {
            let controller = try createOrLoadController()

            guard let nodeID = getSavedNodeID() else {
                print("No saved node ID found in App Group")
                return
            }
            print("Saved node ID: \(nodeID)")

            let device = MTRBaseDevice(nodeID: NSNumber(value: nodeID), controller: controller)
            let readGroup = DispatchGroup()

            // --- ENDPOINT 1: OCCUPANCY (Cluster 1030) ---
            let occCluster = MTRBaseClusterOccupancySensing(device: device, endpointID: NSNumber(value: 1), queue: DispatchQueue.main)
            readGroup.enter()
            occCluster?.readAttributeOccupancy { value, readError in
                if let readError = readError {
                    print("Failed to read Occupancy: \(readError.localizedDescription)")
                } else if let occValue = value {
                    print("Occupancy read: \(occValue) (1=Working, 0=Free)")
                    self.occupancyValue = occValue.intValue == 1 ? "Working" : "Free"
                }
                readGroup.leave()
            }

            // --- ENDPOINT 2: TEMPERATURE (Cluster 1026) ---
            let tempCluster = MTRBaseClusterTemperatureMeasurement(device: device, endpointID: NSNumber(value: 2), queue: DispatchQueue.main)
            readGroup.enter()
            tempCluster?.readAttributeMeasuredValue { value, readError in
                if let readError = readError {
                    print("Failed to read Temperature: \(readError.localizedDescription)")
                } else if let tempValue = value {
                    let calcTemp = Double(truncating: tempValue) / 100.0
                    print("Temperature read: \(tempValue) (\(calcTemp) °C)")
                    self.temperatureValue = String(format: "%.2f °C", calcTemp)
                }
                readGroup.leave()
            }

            // --- ENDPOINT 3: RELATIVE HUMIDITY (Cluster 1029) ---
            let humCluster = MTRBaseClusterRelativeHumidityMeasurement(device: device, endpointID: NSNumber(value: 3), queue: DispatchQueue.main)
            readGroup.enter()
            humCluster?.readAttributeMeasuredValue { value, readError in
                if let readError = readError {
                    print("Failed to read Humidity: \(readError.localizedDescription)")
                } else if let humValue = value {
                    let calcHum = Double(truncating: humValue) / 100.0
                    print("Humidity read: \(humValue) (\(calcHum) %)")
                    self.humidityValue = String(format: "%.1f %%", calcHum)
                }
                readGroup.leave()
            }

            readGroup.notify(queue: .main) {
                print("Sensor query completed.")
            }
            
        } catch {
            print("Failed to read sensors: \(error)")
        }
    }
    

    /// Sends an On/Off/Toggle command to Endpoint 5 (On/Off Light)
    func toggleBoardLED() {
        do {
            let controller = try createOrLoadController()
            guard let nodeID = getSavedNodeID() else {
                print("No saved node ID found")
                return
            }

            let device = MTRBaseDevice(nodeID: NSNumber(value: nodeID), controller: controller)
            
            // Target Endpoint 5 (On/Off Light)
            guard let onOffCluster = MTRBaseClusterOnOff(
                device: device,
                endpointID: NSNumber(value: 5),
                queue: DispatchQueue.main
            ) else {
                print("Failed to initialize OnOff cluster for Endpoint 5")
                return
            }

            // Send standard Matter Toggle command
            onOffCluster.toggle { [weak self] error in
                if let error = error {
                    print("Toggle LED failed: \(error.localizedDescription)")
                } else {
                    print("Board LED toggled successfully on Endpoint 5")
                    self?.isLedOn.toggle()
                }
            }
        } catch {
            print("Failed to control light: \(error)")
        }
    }
}

// Interactive Sensor Card component
struct ToggleSensorCard: View {
    var icon: String
    var iconColor: Color
    var value: String
    var label: String
    var isOn: Bool
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading) {
                HStack {
                    Circle()
                        .fill((isOn ? iconColor : Color.gray).opacity(0.15))
                        .frame(width: 48, height: 48)
                        .overlay(
                            Image(systemName: icon)
                                .foregroundColor(isOn ? iconColor : Color.gray)
                                .font(.system(size: 20, weight: .medium))
                        )
                    Spacer()
                    Image(systemName: isOn ? "lightbulb.fill" : "lightbulb")
                        .foregroundColor(isOn ? .yellow : .gray)
                        .font(.system(size: 18))
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 4) {
                    Text(value)
                        .font(.system(size: 24, weight: .bold))
                        .foregroundColor(.primary)
                    Text(label)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(20)
            .frame(height: 160)
            .background(Color(uiColor: .secondarySystemGroupedBackground))
            .cornerRadius(24)
            .shadow(color: Color.black.opacity(0.04), radius: 8, x: 0, y: 4)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Reusable Sensor Card Component (Adaptive to Light and Dark Mode)
struct SensorCard: View {
    var icon: String
    var iconColor: Color
    var value: String
    var label: String
    
    var body: some View {
        VStack(alignment: .leading) {
            Circle()
                .fill(iconColor.opacity(0.15))
                .frame(width: 48, height: 48)
                .overlay(
                    Image(systemName: icon)
                        .foregroundColor(iconColor)
                        .font(.system(size: 20, weight: .medium))
                )
            
            Spacer()
            
            VStack(alignment: .trailing, spacing: 4) {
                Text(value)
                    .font(.system(size: 24, weight: .bold))
                    .foregroundColor(.primary) // Dynamic text color for dark/light mode
                Text(label)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(20)
        .frame(height: 160)
        .background(Color(uiColor: .secondarySystemGroupedBackground)) // Adaptive background color
        .cornerRadius(24)
        .shadow(color: Color.black.opacity(0.04), radius: 8, x: 0, y: 4)
    }
}

// MARK: - Main Content View
struct ContentView: View {
    
    @State private var state = ContentViewState()
    
    // Blue Color Palette
    let brandBlue = Color.blue
    let darkBlueGradient = LinearGradient(
        gradient: Gradient(colors: [
            Color(red: 0.08, green: 0.35, blue: 0.85),
            Color(red: 0.05, green: 0.20, blue: 0.55)
        ]),
        startPoint: .topLeading, endPoint: .bottomTrailing
    )
    
    var body: some View {
        ZStack {
            // Adaptive System Background
            Color(uiColor: .systemGroupedBackground)
                .ignoresSafeArea()
            
            VStack(spacing: 24) {
                // Header
                HStack {
                    Text("Krasamo: Custom matter controller")
                        .font(.system(size: 36, weight: .heavy, design: .rounded))
                        .foregroundColor(.primary)
                        .lineLimit(2)
                        .minimumScaleFactor(0.7)
                    Spacer()
                }
                .padding(.horizontal, 24)
                .padding(.top, 10)
                
                // Top Banner
                HStack {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Sensor Status")
                            .font(.system(size: 22, weight: .bold, design: .serif))
                            .foregroundColor(.white)
                        Text("Keep track of your environment\nreadings seamlessly.")
                            .font(.system(size: 14))
                            .foregroundColor(.white.opacity(0.85))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Button(action: {
                        state.readSensors()
                    }) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .foregroundColor(.white)
                            .padding(14)
                            .background(Color.white.opacity(0.2))
                            .clipShape(Circle())
                    }
                }
                .padding(24)
                .background(
                    RoundedRectangle(cornerRadius: 24)
                        .fill(darkBlueGradient)
                )
                .padding(.horizontal, 24)
                
                // Category Tabs
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 16) {
                        Button(action: {
                            // Secondary action
                        }) {
                            Image(systemName: "plus")
                                .foregroundColor(.secondary)
                                .padding(16)
                                .background(Color(uiColor: .secondarySystemGroupedBackground))
                                .cornerRadius(16)
                                .shadow(color: Color.black.opacity(0.02), radius: 5)
                        }
                        
                        Text("Living room")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 24)
                            .padding(.vertical, 16)
                            .background(brandBlue)
                            .cornerRadius(16)
                        
                        Text("Bedroom")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(.primary)
                            .padding(.horizontal, 24)
                            .padding(.vertical, 16)
                            .background(Color(uiColor: .secondarySystemGroupedBackground))
                            .cornerRadius(16)
                            .shadow(color: Color.black.opacity(0.02), radius: 5)
                    }
                    .padding(.horizontal, 24)
                }
                
             
                
                // Sensor Grid
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 20) {
                    SensorCard(icon: "thermometer", iconColor: Color.indigo, value: state.temperatureValue, label: "Temperature")
                    SensorCard(icon: "drop.fill", iconColor: Color.blue, value: state.humidityValue, label: "Moisture")
                    // Add inside your Sensor Grid in ContentView
                    Button(action: {
                        state.toggleBoardLED()
                    }) {
                        VStack(alignment: .leading) {
                            HStack {
                                Circle()
                                    .fill((state.isLedOn ? Color.yellow : Color.gray).opacity(0.15))
                                    .frame(width: 48, height: 48)
                                    .overlay(
                                        Image(systemName: state.isLedOn ? "lightbulb.fill" : "lightbulb")
                                            .foregroundColor(state.isLedOn ? .yellow : .gray)
                                            .font(.system(size: 20, weight: .medium))
                                    )
                                Spacer()
                            }

                            Spacer()

                            VStack(alignment: .trailing, spacing: 4) {
                                Text(state.isLedOn ? "ON" : "OFF")
                                    .font(.system(size: 24, weight: .bold))
                                    .foregroundColor(.primary)
                                Text("Board LED")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundColor(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                        .padding(20)
                        .frame(height: 160)
                        .background(Color(uiColor: .secondarySystemGroupedBackground))
                        .cornerRadius(24)
                        .shadow(color: Color.black.opacity(0.04), radius: 8, x: 0, y: 4)
                    }
                    .buttonStyle(.plain)
                    SensorCard(icon: "network", iconColor: brandBlue, value: state.deviceAvailable ? "Online" : "Ready", label: "Status")
                }
                .padding(.horizontal, 24)
                
                Spacer()
            }
            
            // Floating Action Button
            VStack {
                Spacer()
                HStack {
                    Spacer()
                    Button(action: {
                        Task { await state.startMatterParing() }
                    }) {
                        Image(systemName: "plus")
                            .font(.system(size: 24, weight: .medium))
                            .foregroundColor(.white)
                            .frame(width: 64, height: 64)
                            .background(brandBlue)
                            .clipShape(Circle())
                            .shadow(color: brandBlue.opacity(0.35), radius: 12, x: 0, y: 6)
                    }
                    .padding(.trailing, 24)
                    .padding(.bottom, 30)
                }
            }
        }
    }
}

#Preview {
    ContentView()
}
