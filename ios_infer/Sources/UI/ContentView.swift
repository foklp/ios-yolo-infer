import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @ObservedObject var vm: ServerViewModel

    @State private var showModelPicker = false
    @State private var showJSONPicker = false
    @State private var shareItem: ShareItem?
    @State private var showParams = true
    @State private var showClasses = false
    @State private var showDebug = true

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                header
                statusCard
                previewCard
                controlCard
                paramsCard
                modelCard
                debugCard
                logCard
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 28)
        }
        .background(CSPalette.background.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showModelPicker) {
            // .item 才能覆盖 .onnx 这种系统未注册 UTI 的文件
            DocumentPicker(types: [.item]) { url in
                vm.importModel(from: url)
            }
        }
        .sheet(isPresented: $showJSONPicker) {
            DocumentPicker(types: [.item]) { url in
                vm.importControlJSON(from: url)
            }
        }
        .sheet(item: $shareItem) { item in
            ShareSheet(items: [item.url])
        }
    }

    // MARK: - 顶部标题

    private var header: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(CSPalette.accent.opacity(0.16))
                Image(systemName: "scope")
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundStyle(CSPalette.accent)
            }
            .frame(width: 46, height: 46)

            VStack(alignment: .leading, spacing: 1) {
                Text(CoreSightInfo.appTitle)
                    .font(.system(size: 21, weight: .bold))
                Text(CoreSightInfo.subtitle)
                    .font(.system(size: 11, weight: .medium))
                    .tracking(0.8)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)

            HStack(spacing: 6) {
                Circle()
                    .fill(vm.isListening ? CSPalette.accent : Color.gray)
                    .frame(width: 7, height: 7)
                Text(vm.isListening ? "监听中" : (vm.isBusy ? "加载中" : "未监听"))
                    .font(.system(size: 11, weight: .semibold))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Capsule().fill(Color.white.opacity(0.08)))
        }
    }

    // MARK: - 状态

    private var statusCard: some View {
        CSCard(title: "状态", subtitle: "TCP :\(ServerPort.value)") {
            VStack(alignment: .leading, spacing: 10) {
                CSInfoRow(label: "监听", value: vm.statusText)
                CSInfoRow(label: "引擎", value: vm.engineName)
                CSInfoRow(label: "输入", value: "\(vm.inputSize)×\(vm.inputSize)（模型）")

                LazyVGrid(
                    columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)],
                    spacing: 8
                ) {
                    CSStatTile(title: "收包数", value: "\(vm.packetCount)", unit: "帧")
                    CSStatTile(title: "infer_ms", value: "\(vm.lastInferMs)", unit: "ms")
                    CSStatTile(title: "回包", value: String(format: "%.1f", vm.lastReplyMs), unit: "ms")
                    CSStatTile(title: "检测数量", value: "\(vm.lastCount)", unit: "个")
                    CSStatTile(
                        title: "帧尺寸",
                        value: vm.frameWidth > 0 ? "\(vm.frameWidth)×\(vm.frameHeight)" : "-"
                    )
                    CSStatTile(title: "收包 fps", value: String(format: "%.0f", vm.receiveFps), unit: "帧/秒")
                }

                HStack(spacing: 10) {
                    Button {
                        if vm.isListening {
                            vm.stop()
                        } else {
                            vm.start()
                        }
                    } label: {
                        Text(vm.isListening ? "停止监听" : "启动监听")
                            .font(.system(size: 14, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(vm.isListening ? Color(red: 0.85, green: 0.25, blue: 0.25) : CSPalette.accent)
                    .foregroundStyle(vm.isListening ? Color.white : Color.black)

                    Button {
                        vm.resetStats()
                    } label: {
                        Text("清零")
                            .font(.system(size: 14, weight: .semibold))
                            .frame(width: 76)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)
                }

                if !vm.engineDetail.isEmpty {
                    Text(vm.engineDetail)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    // MARK: - 回显

    private var previewCard: some View {
        CSCard(title: "回显", subtitle: "\(vm.inputSize)×\(vm.inputSize) ROI · 检测框 · 准星") {
            VStack(alignment: .leading, spacing: 10) {
                FramePreviewView(
                    image: vm.previewImage,
                    detections: vm.previewDetections,
                    showBoxes: vm.showBoxes,
                    showCrosshair: vm.showCrosshair,
                    crosshair: CGPoint(x: vm.control.crosshairX, y: vm.control.crosshairY),
                    targetIndex: targetIndex,
                    inputSide: vm.inputSize
                )

                HStack(spacing: 18) {
                    Toggle("显示检测框", isOn: $vm.showBoxes)
                        .tint(CSPalette.accent)
                    Toggle("显示准星", isOn: $vm.showCrosshair)
                        .tint(CSPalette.accent)
                }
                .font(.system(size: 12))
            }
        }
    }

    // MARK: - 控制

    private var controlCard: some View {
        CSCard(title: "控制", subtitle: vm.control.summary) {
            VStack(alignment: .leading, spacing: 12) {
                CSToggleRow(
                    title: "控制总开关",
                    hint: "关闭时回包只带原始检测框，dx/dy 恒为 0",
                    isOn: $vm.control.controlEnabled
                )

                Divider().background(Color.white.opacity(0.08))

                targetSection
                sendSection

                Divider().background(Color.white.opacity(0.08))

                classFilterSection
            }
        }
    }

    private var targetSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("目标选择模式")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Picker("目标选择模式", selection: $vm.control.targetMode) {
                ForEach(TargetMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            Text("锁定部位")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Picker("锁定部位", selection: $vm.control.aimPart) {
                ForEach(AimPart.allCases) { part in
                    Text(part.title).tag(part)
                }
            }
            .pickerStyle(.segmented)
        }
    }

    private var sendSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            CSToggleRow(
                title: "锁定保持",
                hint: "按 trackId 维持同一目标，保持时间内不换、需近 10px 才切",
                isOn: $vm.control.lockEnabled
            )
            CSToggleRow(
                title: "连续发送",
                hint: "关闭时只在「手动测试」的短窗口内回带位移",
                isOn: $vm.control.continuousSend
            )
        }
    }

    private var classFilterSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            CSToggleRow(
                title: "类目过滤",
                hint: "只影响推理后的回包/上屏/选目标，不重载模型",
                isOn: $vm.control.classFilterEnabled
            )

            Button {
                withAnimation(.easeInOut(duration: 0.18)) { showClasses.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Text("已启用类目 \(vm.enabledClasses.count)/\(ClassCatalog.count)")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Image(systemName: showClasses ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showClasses {
                ForEach(ClassCatalog.items) { item in
                    Toggle(isOn: Binding(
                        get: { vm.isClassEnabled(item.id) },
                        set: { vm.setClassEnabled(item.id, $0) }
                    )) {
                        HStack(spacing: 8) {
                            Circle()
                                .fill(item.color)
                                .frame(width: 8, height: 8)
                            Text("\(item.id) · \(item.name)")
                                .font(.system(size: 13))
                        }
                    }
                    .tint(CSPalette.accent)
                    .disabled(!vm.control.classFilterEnabled)
                }
            }
        }
    }

    // MARK: - 参数

    private var paramsCard: some View {
        CSCollapsibleCard(title: "参数", subtitle: "改动立即生效并持久化", expanded: $showParams) {
            VStack(alignment: .leading, spacing: 10) {
                basicParams
                Divider().background(Color.white.opacity(0.08))
                timeoutParams
                Divider().background(Color.white.opacity(0.08))
                lockParams
            }
        }
    }

    private var basicParams: some View {
        VStack(alignment: .leading, spacing: 10) {
            CSSliderRow(
                title: "近距增益 kp_lo",
                value: $vm.control.kpLo,
                range: ControlSettings.Limits.kpLo,
                format: "%.2f",
                hint: "小误差时走这一段，稳；误差远小于 db 时基本只有它"
            )
            CSSliderRow(
                title: "远距增益 kp_hi",
                value: $vm.control.kpHi,
                range: ControlSettings.Limits.kpHi,
                format: "%.2f",
                hint: "大误差时走这一段，快；两段按误差平方平滑混合"
            )
            CSSliderRow(
                title: "低段拐点 db",
                value: $vm.control.dbPx,
                range: ControlSettings.Limits.db,
                format: "%.1f",
                unit: " px",
                hint: "误差 = db 时两段增益取中值，相当于原来的死区"
            )
            CSSliderRow(
                title: "高段拐点 r_acq",
                value: $vm.control.rAcqPx,
                range: ControlSettings.Limits.rAcq,
                format: "%.0f",
                unit: " px",
                hint: "误差超过它基本走满 kp_hi"
            )
            CSSliderRow(
                title: "速度前馈 k_ff",
                value: $vm.control.kFF,
                range: ControlSettings.Limits.kFF,
                format: "%.2f",
                hint: "按目标速度补位移，1.02 = 略微超前，消掉追帧滞后"
            )
            CSSliderRow(
                title: "静止抑制 w_stat",
                value: $vm.control.wStat,
                range: ControlSettings.Limits.wStat,
                format: "%.2f",
                hint: "μ0（静止模式概率）越大前馈越弱，1 = 静止时完全不给前馈"
            )
            CSSliderRow(
                title: "死区",
                value: $vm.control.deadzonePx,
                range: ControlSettings.Limits.deadzone,
                format: "%.0f",
                unit: " px"
            )
            CSSliderRow(
                title: "最大单次位移",
                value: $vm.control.maxStepPx,
                range: ControlSettings.Limits.maxStep,
                format: "%.0f",
                unit: " px"
            )
            CSSliderRow(
                title: "最低置信度",
                value: $vm.control.minConfidence,
                range: ControlSettings.Limits.minConfidence,
                format: "%.2f",
                hint: "低于该值的框不参与选目标（仍会回包）"
            )
        }
    }

    private var timeoutParams: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("超时阈值")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Picker("超时阈值", selection: $vm.control.timeoutMs) {
                ForEach(ControlSettings.Limits.timeoutOptions, id: \.self) { ms in
                    Text("\(ms) ms").tag(ms)
                }
            }
            .pickerStyle(.segmented)

            CSSliderRow(
                title: "延迟帧数 D",
                value: $vm.control.deadtimeFrames,
                range: ControlSettings.Limits.deadtime,
                format: "%.1f",
                unit: " 帧",
                hint: "看到画面比现在晚几帧（含推理与链路），1 帧 ≈ 38ms"
            )
            CSSliderRow(
                title: "前馈提前 lead",
                value: $vm.control.lead,
                range: ControlSettings.Limits.leadFrames,
                format: "%.1f",
                unit: " 帧",
                hint: "在延迟之外再多预测几帧，抵消控制周期"
            )
        }
    }

    private var lockParams: some View {
        VStack(alignment: .leading, spacing: 10) {
            CSSliderRow(
                title: "锁定保持时间",
                value: Binding(
                    get: { Double(vm.control.lockHoldMs) },
                    set: { vm.control.lockHoldMs = Int($0.rounded()) }
                ),
                range: lockHoldRange,
                format: "%.0f",
                unit: " ms"
            )
            CSSliderRow(
                title: "最大切换距离",
                value: $vm.control.maxSwitchDistancePx,
                range: ControlSettings.Limits.switchDistance,
                format: "%.0f",
                unit: " px"
            )
            CSSliderRow(
                title: "准星 X",
                value: $vm.control.crosshairX,
                range: 0...Double(vm.inputSize),
                format: "%.0f",
                unit: " px"
            )
            CSSliderRow(
                title: "准星 Y",
                value: $vm.control.crosshairY,
                range: 0...Double(vm.inputSize),
                format: "%.0f",
                unit: " px"
            )
        }
    }

    private var lockHoldRange: ClosedRange<Double> {
        Double(ControlSettings.Limits.lockHold.lowerBound)...Double(ControlSettings.Limits.lockHold.upperBound)
    }

    // MARK: - 模型

    private var modelCard: some View {
        CSCard(title: "模型", subtitle: "本地导入 · 不内置进 IPA") {
            VStack(alignment: .leading, spacing: 10) {
                if let info = vm.modelInfo {
                    CSInfoRow(label: "当前模型", value: info.fileName)
                    CSInfoRow(label: "大小", value: info.sizeText)
                    CSInfoRow(label: "修改时间", value: info.modifiedText)
                } else {
                    Text("未导入模型：先点「导入模型」选择本地 .onnx")
                        .font(.system(size: 12))
                        .foregroundStyle(CSPalette.warning)
                }

                if vm.isImportingModel {
                    HStack(spacing: 8) {
                        ProgressView().scaleEffect(0.8)
                        Text("正在复制模型到沙盒…")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 10) {
                    Text("输入边长")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Picker("输入边长", selection: Binding(
                        get: { vm.inputSize },
                        set: { vm.setInputSize($0) }
                    )) {
                        ForEach(InputSizeStore.options, id: \.self) { size in
                            Text("\(size)").tag(size)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                HStack(spacing: 10) {
                    Button {
                        showModelPicker = true
                    } label: {
                        Text(vm.modelInfo == nil ? "导入模型" : "替换模型")
                            .font(.system(size: 14, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(CSPalette.accent)
                    .foregroundStyle(.black)
                    .disabled(vm.isImportingModel)

                    Button {
                        vm.deleteModel()
                    } label: {
                        Text("删除")
                            .font(.system(size: 14, weight: .semibold))
                            .frame(width: 76)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.bordered)
                    .tint(Color(red: 0.92, green: 0.33, blue: 0.33))
                    .disabled(vm.modelInfo == nil || vm.isImportingModel)
                }

                Button {
                    vm.cleanupTemporaryFiles()
                } label: {
                    Text("清理临时文件")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.bordered)
                .tint(.white)
                .disabled(vm.isImportingModel)

                Text("清理只删临时产物：旧模型副本、Documents/tmp、导出的 JSON、预览缓存。current.onnx 与参数配置保留。")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if !vm.modelNote.isEmpty {
                    Text(vm.modelNote)
                        .font(.system(size: 11))
                        .foregroundStyle(CSPalette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text("输入边长必须与模型一致：320 模型选 320，416 模型选 416。选错会一直 0 框，日志里会有 ORT 报错原文。")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("选不到文件时：先在「文件」App 里把 .onnx 存到「我的 iPhone」本地目录再选。")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("保存位置：Documents/models/current.onnx。运行中替换会先停监听、再重建推理引擎。")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - 调试

    private var debugCard: some View {
        CSCollapsibleCard(title: "调试", subtitle: "目标 · 位移 · 参数 JSON", expanded: $showDebug) {
            VStack(alignment: .leading, spacing: 8) {
                CSInfoRow(label: "当前目标", value: targetText)
                CSInfoRow(label: "trackId", value: trackText)
                CSInfoRow(label: "目标中心", value: centerText)
                CSInfoRow(label: "跟踪速度", value: velocityText)
                CSInfoRow(label: "模式 μ0", value: muText)
                CSInfoRow(label: "延迟 D", value: deadtimeText)
                CSInfoRow(label: "视角位移 M", value: viewportText)
                CSInfoRow(label: "增益 kp_eff", value: kpEffText)
                CSInfoRow(label: "控制量 u", value: controlText)
                CSInfoRow(label: "误差 e", value: errorText)
                CSInfoRow(label: "标定 gHat", value: gainText)
                CSInfoRow(label: "dx / dy", value: deltaText)
                CSInfoRow(
                    label: "实际发送",
                    value: sendText,
                    tint: vm.controlResult?.hasDisplacement == true ? CSPalette.accent : Color.primary
                )
                CSInfoRow(label: "控制 fps", value: String(format: "%.0f", vm.controlFps))
                CSInfoRow(label: "发送 fps", value: String(format: "%.0f", vm.sendFps))

                HStack(spacing: 10) {
                    Button {
                        vm.manualPulse()
                    } label: {
                        Text("手动测试")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                    }
                    .buttonStyle(.bordered)

                    Button {
                        vm.resetCalibration()
                    } label: {
                        Text("重置标定")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                    }
                    .buttonStyle(.bordered)
                }
                .tint(.white)

                HStack(spacing: 10) {
                    Button {
                        if let url = vm.exportControlURL() {
                            shareItem = ShareItem(url: url)
                        }
                    } label: {
                        Text("导出 JSON")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                    }
                    .buttonStyle(.bordered)

                    Button {
                        showJSONPicker = true
                    } label: {
                        Text("导入 JSON")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                    }
                    .buttonStyle(.bordered)
                }
                .tint(.white)

                Button {
                    vm.resetControlDefaults()
                } label: {
                    Text("恢复默认参数")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                }
                .buttonStyle(.bordered)
                .tint(.white)

                Toggle("帧日志落盘", isOn: $vm.frameLogEnabled)
                    .font(.system(size: 13))

                if !vm.frameLogs.isEmpty {
                    Picker("回放文件", selection: $vm.selectedFrameLog) {
                        ForEach(vm.frameLogs, id: \.self) { url in
                            Text(url.lastPathComponent).tag(Optional(url))
                        }
                    }
                    .font(.system(size: 12))
                }

                HStack(spacing: 10) {
                    Button {
                        vm.replaySelectedLog()
                    } label: {
                        Text(vm.isReplaying ? "回放中…" : "离线回放")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                    }
                    .buttonStyle(.bordered)
                    .disabled(vm.selectedFrameLog == nil || vm.isReplaying)

                    Button {
                        if let url = vm.selectedFrameLog {
                            shareItem = ShareItem(url: url)
                        }
                    } label: {
                        Text("分享日志")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                    }
                    .buttonStyle(.bordered)
                    .disabled(vm.selectedFrameLog == nil)
                }
                .tint(.white)

                if !vm.replaySummary.isEmpty {
                    Text(vm.replaySummary)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .onAppear { vm.refreshFrameLogs() }
        }
    }

    // MARK: - 日志

    private var logCard: some View {
        CSCard(title: "事件日志", subtitle: "\(vm.logs.count)/30") {
            VStack(alignment: .leading, spacing: 6) {
                if vm.logs.isEmpty {
                    Text("暂无事件")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(vm.logs.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    // MARK: - 调试文本

    private var targetIndex: Int? {
        guard let result = vm.controlResult, result.targetIndex >= 0 else { return nil }
        return Int(result.targetIndex)
    }

    private var targetText: String {
        guard let index = targetIndex, index < vm.previewDetections.count else { return "无" }
        let det = vm.previewDetections[index]
        return "\(ClassCatalog.name(det.classId)) · \(String(format: "%.2f", det.score))"
    }

    private var centerText: String {
        guard let result = vm.controlResult, result.hasTarget else { return "-" }
        return String(format: "%.1f, %.1f", result.cx, result.cy)
    }

    private var trackText: String {
        let id = vm.controlDebug.trackId
        return id >= 0 ? "#\(id)" : "-"
    }

    private var velocityText: String {
        guard vm.controlDebug.trackId >= 0 else { return "-" }
        return String(format: "%.0f, %.0f px/s", vm.controlDebug.vx, vm.controlDebug.vy)
    }

    private var errorText: String {
        guard vm.controlDebug.trackId >= 0 else { return "-" }
        return String(format: "%.1f / %.1f", vm.controlDebug.ex, vm.controlDebug.ey)
    }

    private var muText: String {
        guard vm.controlDebug.trackId >= 0 else { return "-" }
        return String(format: "%.2f（静止）", vm.controlDebug.mu0)
    }

    private var deadtimeText: String {
        String(format: "%.1f 帧", vm.controlDebug.deadtimeFrames)
    }

    private var viewportText: String {
        String(format: "%.0f / %.0f px", vm.controlDebug.mx, vm.controlDebug.my)
    }

    private var kpEffText: String {
        guard vm.controlDebug.trackId >= 0 else { return "-" }
        return String(format: "%.3f", vm.controlDebug.kpEff)
    }

    private var controlText: String {
        guard vm.controlDebug.trackId >= 0 else { return "-" }
        return String(format: "%.1f / %.1f", vm.controlDebug.ux, vm.controlDebug.uy)
    }

    private var gainText: String {
        String(format: "%.3f", vm.controlDebug.gHat)
    }

    private var deltaText: String {
        guard let result = vm.controlResult else { return "-" }
        return String(format: "%.1f / %.1f", result.dx, result.dy)
    }

    private var sendText: String {
        guard let result = vm.controlResult, result.hasDisplacement else { return "0.0 / 0.0" }
        return String(format: "%.1f / %.1f", result.dx, result.dy)
    }
}

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView(vm: ServerViewModel())
    }
}
