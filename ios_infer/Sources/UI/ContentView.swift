import SwiftUI

struct ContentView: View {
    @ObservedObject var vm: ServerViewModel

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    statusCard
                    previewCard
                    displayCard
                    classFilterCard
                    controlsCard
                    metricsRow
                    connectionCard
                    logCard
                }
                .padding(16)
            }
            .background(Color(red: 0.06, green: 0.07, blue: 0.09).ignoresSafeArea())
            .navigationTitle(CoreSightInfo.navTitle)
            .navigationBarTitleDisplayMode(.inline)
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - 状态

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Circle()
                    .fill(vm.isListening ? Color.green : Color.red)
                    .frame(width: 12, height: 12)
                Text(vm.statusText)
                    .font(.headline)
                Spacer()
                if vm.isBusy {
                    ProgressView().scaleEffect(0.8)
                }
            }

            InfoRow(label: "引擎", value: vm.engineName)
            if !vm.engineDetail.isEmpty {
                Text(vm.engineDetail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            InfoRow(label: "传输", value: "TCP :\(ServerPort.value)")
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CardBackground())
    }

    // MARK: - 画面回显

    private var previewCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Android ROI 回显")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(vm.frameWidth > 0 ? "\(vm.frameWidth)×\(vm.frameHeight)" : "等待画面")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            FramePreviewView(
                image: vm.previewImage,
                detections: vm.previewDetections,
                showBoxes: vm.showBoxes,
                showCrosshair: vm.showCrosshair
            )
        }
        .padding(16)
        .background(CardBackground())
    }

    // MARK: - 显示开关

    private var displayCard: some View {
        VStack(spacing: 10) {
            Toggle(isOn: $vm.showBoxes) {
                Text("显示检测框").font(.subheadline)
            }
            Toggle(isOn: $vm.showCrosshair) {
                Text("显示中心准星").font(.subheadline)
            }
        }
        .padding(16)
        .background(CardBackground())
    }

    // MARK: - 类目过滤

    private var classFilterCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("类目过滤")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text("\(vm.enabledClasses.count)/\(ClassCatalog.count) 开启")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            ForEach(ClassCatalog.items) { item in
                Toggle(isOn: Binding(
                    get: { vm.isClassEnabled(item.id) },
                    set: { vm.setClassEnabled(item.id, $0) }
                )) {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(item.color)
                            .frame(width: 9, height: 9)
                        Text("\(item.id) · \(item.name)")
                            .font(.subheadline)
                    }
                }
            }

            Text("未勾选的类目只在推理后过滤：不回包、不上屏，模型仍然完整推理。")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .background(CardBackground())
    }

    // MARK: - 控制

    private var controlsCard: some View {
        VStack(spacing: 14) {
            HStack(spacing: 12) {
                Button {
                    if vm.isListening {
                        vm.stop()
                    } else {
                        vm.start()
                    }
                } label: {
                    Text(vm.isListening ? "停止监听" : "启动监听")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(vm.isListening ? Color.red.opacity(0.85) : Color.accentColor)
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }

                Button {
                    vm.resetStats()
                } label: {
                    Text("清零")
                        .font(.headline)
                        .frame(width: 88)
                        .padding(.vertical, 12)
                        .background(Color.white.opacity(0.12))
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }
            }

            Text("只保留 TCP :9000 推理链路：收到 320×320 帧 → 本机推理 → 过滤类目 → 回包。")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(16)
        .background(CardBackground())
    }

    // MARK: - 指标

    private var metricsRow: some View {
        HStack(spacing: 12) {
            MetricCard(
                title: "收包 fps",
                value: String(format: "%.1f", vm.receiveFps),
                unit: "帧/秒"
            )
            MetricCard(title: "infer_ms", value: "\(vm.lastInferMs)", unit: "ms")
            MetricCard(title: "检测数量", value: "\(vm.lastCount)", unit: "个")
        }
    }

    // MARK: - 连接信息

    private var connectionCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            InfoRow(label: "对端 IP", value: vm.lastPeer)
            InfoRow(label: "本机 IP", value: vm.localIPs.first ?? "-")
            if vm.localIPs.count > 1 {
                Text(vm.localIPs.dropFirst().joined(separator: "  ·  "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            InfoRow(label: "帧尺寸", value: vm.frameWidth > 0 ? "\(vm.frameWidth)×\(vm.frameHeight)" : "-")
            InfoRow(label: "启用类目", value: vm.enabledClassSummary)
            Divider().background(Color.white.opacity(0.1))
            Text("Android 端连接本机 IP:9000；个人热点网关为 172.20.10.1，手机通常是 172.20.10.2。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CardBackground())
    }

    // MARK: - 日志

    private var logCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("事件日志")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text("\(vm.logs.count)/30")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if vm.logs.isEmpty {
                Text("暂无事件")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(vm.logs.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CardBackground())
    }
}

// MARK: - 组件

private struct InfoRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 72, alignment: .leading)
            Text(value)
                .font(.system(.footnote, design: .monospaced))
                .foregroundStyle(.primary)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }
}

private struct MetricCard: View {
    let title: String
    let value: String
    let unit: String

    var body: some View {
        VStack(spacing: 4) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 26, weight: .semibold, design: .rounded))
                .minimumScaleFactor(0.6)
                .lineLimit(1)
            Text(unit)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
        .background(CardBackground())
    }
}

private struct CardBackground: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 16)
            .fill(Color.white.opacity(0.06))
            .overlay(
                RoundedRectangle(cornerRadius: 16)
                    .stroke(Color.white.opacity(0.08), lineWidth: 1)
            )
    }
}

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView(vm: ServerViewModel())
    }
}
