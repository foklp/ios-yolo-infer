import SwiftUI

struct ContentView: View {
    @ObservedObject var vm: ServerViewModel

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    statusCard
                    controlsCard
                    metricsRow
                    connectionCard
                    logCard
                }
                .padding(16)
            }
            .background(Color(red: 0.06, green: 0.07, blue: 0.09).ignoresSafeArea())
            .navigationTitle("YOLO 320 推理端")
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
            InfoRow(label: "传输", value: vm.transport.displayName)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CardBackground())
    }

    // MARK: - 控制

    private var controlsCard: some View {
        VStack(spacing: 14) {
            Picker("模式", selection: $vm.mode) {
                ForEach(InferMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            Picker("传输", selection: $vm.transport) {
                ForEach(TransportMode.allCases) { item in
                    Text(item.displayName).tag(item)
                }
            }
            .pickerStyle(.segmented)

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

            Text("推理模式下平板请求会阻塞在推理队列里串行执行；Echo 模式只验证连通性与 RTT。")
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
            MetricCard(title: "收包数", value: "\(vm.packetCount)", unit: "帧")
            MetricCard(title: "infer_ms", value: "\(vm.lastInferMs)", unit: "ms")
            MetricCard(title: "回包", value: String(format: "%.1f", vm.lastReplyMs), unit: "ms")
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
            InfoRow(label: "最近结果", value: "\(vm.lastCount) 个框")
            Divider().background(Color.white.opacity(0.1))
            Text("iPad / 安卓端连接本机 IP:9000；个人热点网关为 172.20.10.1，手机通常是 172.20.10.2。")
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
