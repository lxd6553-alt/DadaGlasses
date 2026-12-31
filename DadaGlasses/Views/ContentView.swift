import SwiftUI

struct ContentView: View {
    @EnvironmentObject var ble: GlassesBLEManager
    @EnvironmentObject var voice: DadaVoiceEngine
    @State private var selectedTab = 0

    var body: some View {
        TabView(selection: $selectedTab) {
            VoiceHomeView(switchToSettings: { selectedTab = 3 })
                .tabItem {
                    Label("达达 AI", systemImage: "waveform.circle.fill")
                }
                .tag(0)

            NavigationViewTab()
                .tabItem {
                    Label("实景导航", systemImage: "location.north.circle.fill")
                }
                .tag(1)

            CameraViewTab()
                .tabItem {
                    Label("眼镜相机", systemImage: "camera.viewfinder")
                }
                .tag(2)

            SettingsViewTab()
                .tabItem {
                    Label("眼镜设置", systemImage: "slider.horizontal.3")
                }
                .tag(3)
        }
        .tint(Color(red: 0.22, green: 0.97, blue: 0.84))
    }
}
