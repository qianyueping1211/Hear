import SwiftUI
import UIKit
import AVFoundation
import Foundation
import UniformTypeIdentifiers

struct SettingsView: View {
    @EnvironmentObject var session: LiveSession
    @Environment(\.dismiss) private var dismiss
    @State private var importRequest: ModelImportRequest?
    @State private var confirmKind: LiveSession.ModelKind?
    /// 正在配置哪个本地模型
    @State private var localEdit: LocalEdit?
    /// 配置窗口里选了什么（下载 / 本地导入）
    @State private var localEditAction: LocalEditAction?
    @ObservedObject private var log = AppLog.shared
    @ObservedObject private var llm = LLMSettings.shared
    @ObservedObject private var cloud = CloudSync.shared
    @State private var voiceSampleStore = FixedVoiceSampleStore.shared
    @State private var showVoiceSampleRecorder = false
    @State private var showCloudPicker = false
    @State private var showHeadphoneOutputHelp = false
    /// 授权 iCloud 云盘的说明框（系统的授权框弹不出来时才需要）
    @State private var askCloudAuth = false
    /// 模型管理里的页签：0 = 本地模型，1 = 云端模型
    @State private var modelTab = 0
    /// 正在配置哪一个云端模型（各模型独立配置地址）
    @State private var cloudEdit: CloudEdit?
    /// 本地网络权限没开：弹提示告诉用户去哪儿开
    @State private var showLocalNetworkHelp = false

    /// 刚选了云端引擎：查一下本地网络权限。
    ///
    /// 系统的授权框只问一次，用户选了「不允许」以后 App 再也弹不出来，
    /// 只能自己去 设置 → 隐私与安全性 → 本地网络 里开。
    /// 大部分人不知道这个开关在哪儿，所以这里主动查一下、弹个提示。
    private func checkLocalNetwork() {
        let usesSelfHosted = session.usingCloudASR
            || session.translationEngine == "cloud"
            || (session.voiceClone && session.voiceCloneCloud && session.cloudCloneModel != "edge_tts")
        guard usesSelfHosted else { return }
        let addr = [CloudModel.asr, .mt, .clone]
            .map { session.cloudOwnAddress($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? ""
        guard !addr.isEmpty else { return }
        Task {
            let d = await CloudClient.diagnose(address: addr)
            if d.localNetworkDenied { showLocalNetworkHelp = true }
        }
    }

    /// 云端模型里的一行：名字 + 状态图标（跟本地模型的状态按钮一样）+ 配置入口
    private func cloudRow(title: String, icon: String, status: String,
                          configured: Bool, onConfig: @escaping () -> Void) -> some View {
        let readiness: String
        if !configured {
            readiness = "未配置"
        } else if status.hasPrefix(LiveSession.cloudStatusOK) {
            readiness = LiveSession.cloudStatusOK
        } else if status == LiveSession.cloudStatusUnset {
            readiness = LiveSession.cloudStatusChecking
        } else {
            readiness = status
        }
        let indicator: (symbol: String, color: Color)
        switch readiness {
        case LiveSession.cloudStatusOK: indicator = ("checkmark.circle.fill", .green)
        case LiveSession.cloudStatusLoading: indicator = ("hourglass", .orange)
        case LiveSession.cloudStatusBad: indicator = ("exclamationmark.circle.fill", .secondary)
        case LiveSession.cloudStatusChecking: indicator = ("ellipsis.circle", .secondary)
        default: indicator = ("questionmark.circle", .secondary)
        }
        return modelManagementRow(title: title, icon: icon) {
            Button(action: onConfig) {
                HStack(spacing: 5) {
                    Image(systemName: indicator.symbol)
                        .font(.title3)
                        .foregroundStyle(indicator.color)
                        .frame(width: 34, height: 34)
                    Text(readiness).lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(title)，\(configured ? status : "未配置")")
        }
    }

    private func modelManagementRow<Controls: View>(
        title: String, icon: String, @ViewBuilder controls: () -> Controls
    ) -> some View {
        LabeledContent {
            controls()
                .frame(minHeight: 34)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.title3)
                    .foregroundStyle(.tint)
                    .frame(width: 28)
                Text(title)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
        // 本地和云端两页共用这一行，垂直留白比旧版增加 25%
        .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
    }

    var body: some View {
        NavigationStack {
            Form {
                // MARK: iCloud 同步
                Section {
                    Toggle("iCloud 同步", isOn: cloudBinding)
                    if cloud.enabled {
                        LabeledContent("上次同步") {
                            if cloud.syncing {
                                ProgressView()
                            } else {
                                Text(cloud.lastSync.map { Self.timeText($0) } ?? "还没有同步")
                            }
                        }
                        HStack {
                            Button("立即同步") { cloud.syncNow() }
                            Spacer()
                            // 文件写进去了但 iCloud 没传上去的时候用这个重传一遍
                            Button("重新上传设置") { cloud.reuploadSettings() }
                                .disabled(cloud.syncing)
                        }
                    }
                    if cloud.enabled && !cloud.hasFolder {
                        // 只有系统还没给过云盘权限时才有这一个按钮（授权一次，以后不用再管）
                        Button("授权 iCloud 云盘") { askCloudAuth = true }
                            .buttonStyle(.bordered)
                    }
                    if let m = cloud.message {
                        Text(m).font(.footnote).foregroundStyle(.orange)
                    }
                } header: {
                    Text("iCloud 同步")
                }

                // MARK: 引擎管理（语音识别 / 文本翻译 / 声音克隆）
                Section {
                    asrEngineRow
                    translationEngineRow
                    voiceCloneEngineRow
                } header: {
                    Text("引擎管理")
                }

                // MARK: 模型管理（本地模型 / 云端模型）
                Section {
                    // 页签自己画：高度和字号都能自己定
                    // （系统的分段控件高度跟着 controlSize 变，字号又比界面里其它文字小）
                    ModelTabBar(selection: $modelTab, titles: ["本地模型", "云端模型"])
                        // 页签和下面第一行之间不要有横线
                        .listRowSeparator(.hidden)
                        // 顶部多留一点，离"模型管理"这个标题远一点；
                        // 下面不留，跟第一行贴紧
                        .listRowInsets(EdgeInsets(top: 24, leading: 16, bottom: 0, trailing: 16))

                    if modelTab == 0 {
                        modelRow(.senseVoice, title: "语音识别（SenseVoice）", icon: "hare",
                                 status: session.senseStatus)
                        modelRow(.translation, title: "翻译模型（MT）", icon: "character.book.closed",
                                 status: session.translationStatus)
                        // 本地声音克隆（ZipVoice）代码保留，界面暂隐藏
                        // 选哪个 .gguf、清缓存，都放到各自的"配置"窗口里
                    } else {
                        // 各云端模型独立配置（保持单行简洁，不附带具体模型名避免换行）
                        ForEach(CloudModel.allCases) { m in
                            cloudRow(title: m.title, icon: m.icon,
                                     status: session.cloudStatusText(m),
                                     configured: isCloudModelConfigured(m)) {
                                cloudEdit = .model(m)
                            }
                        }
                    }
                    if let err = session.bgDownloadError {
                        Text(err).font(.footnote).foregroundStyle(.red)
                    }
                } header: {
                    Text("模型管理")
                }

                // MARK: 语音识别（收音 → 断句 → 运行方式）
                Section {
                    Picker("声音来源", selection: inputBinding) {
                        Text("手机麦克风").tag("phone")
                        Text("耳机麦克风").tag("headset")
                    }
                    Toggle("语音增强", isOn: $session.voiceProcessing)
                    Toggle("保存完整录音", isOn: $session.saveFullRecording)
                    if session.speakerTrackingAvailable {
                        Toggle("实时翻译时区分说话人", isOn: $session.speakerTrackingEnabled)
                    }
                    VStack(alignment: .leading) {
                        Text("说话灵敏度：\(Int(session.sensitivity)) dB")
                        Slider(value: $session.sensitivity, in: 6...24, step: 1)
                        Text("数值越小越灵敏；环境吵的话调大").font(.caption).foregroundStyle(.secondary)
                    }
                    VStack(alignment: .leading) {
                        Text("停顿多久算一句：\(Int(session.silenceMs)) 毫秒")
                        Slider(value: $session.silenceMs, in: 400...1500, step: 50)
                        Text("短：出结果更快；长：句子更完整").font(.caption).foregroundStyle(.secondary)
                    }
                } header: {
                    Text("语音识别")
                } footer: {
                    if let inputNote { Text(inputNote) }
                }

                // MARK: 翻译与总结
                Section {
                    Toggle("修复断句处的词", isOn: $session.useContext)
                    Picker("灵动岛与锁屏显示", selection: $session.liveActivityOnlyTranslation) {
                        Text("展示译文").tag(true)
                        Text("展示原文和译文").tag(false)
                    }
                    Toggle("灵动岛自动展示", isOn: $session.liveActivityAutoExpand)
                    NavigationLink {
                        LLMSettingsView()
                    } label: {
                        LabeledContent("大模型 API") {
                            Text(llm.active?.name ?? "未配置")
                                .lineLimit(1)
                        }
                    }
                } header: {
                    Text("翻译与总结")
                }

                // MARK: 朗读
                Section {
                    Toggle("自动朗读译文", isOn: $session.speakOutput)
                    Picker("系统朗读声音", selection: $session.systemVoicePreference) {
                        Text("自动识别").tag("auto")
                        Text("女声").tag("female")
                        Text("男声").tag("male")
                    }
                    Picker("声音输出位置", selection: outputBinding) {
                        Text("手机扬声器").tag(AudioOutput.speaker)
                        Text("耳机").tag(AudioOutput.headphones)
                    }
                    .pickerStyle(.menu)
                    .alert("请先连接耳机", isPresented: $showHeadphoneOutputHelp) {
                        Button("好", role: .cancel) {}
                    } message: {
                        Text("连接后，在「声音输出位置」选择「耳机」。")
                    }
                    if session.outputMode == .headphones {
                        Picker("左耳听", selection: $session.leftEar) {
                            Text(session.langA.name).tag("A")
                            Text(session.langB.name).tag("B")
                            Text("不播放").tag("off")
                        }
                        Picker("右耳听", selection: $session.rightEar) {
                            Text(session.langA.name).tag("A")
                            Text(session.langB.name).tag("B")
                            Text("不播放").tag("off")
                        }
                    }
                    Toggle("显示声音图标", isOn: $session.showReadingIcon)
                    Toggle("声音克隆", isOn: $session.voiceClone)
                    Button {
                        showVoiceSampleRecorder = true
                    } label: {
                        LabeledContent("我的固定声纹样本") {
                            if voiceSampleStore.hasSample {
                                Text(String(format: "已录制 %.1f 秒", voiceSampleStore.durationSeconds))
                                    .foregroundStyle(.green)
                            } else {
                                Text("去录制（3~10 秒）")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .foregroundStyle(.primary)
                    if voiceSampleStore.hasSample {
                        Toggle("克隆时优先使用固定声纹", isOn: $voiceSampleStore.preferOverLive)
                    }
                } header: {
                    Text("朗读")
                } footer: {
                    Text("录制 3~10 秒固定声纹后，云端 Qwen3-TTS 声音克隆可直接使用。")
                }

                // MARK: 语言和日志
                Section {
                    Picker("显示语言", selection: $session.chineseDisplayLanguage) {
                        ForEach(ChineseDisplayLanguage.allCases, id: \.self) { language in
                            Text(language.title).tag(language)
                        }
                    }
                    .accessibilityHint("控制中文识别原文和译文的简繁显示")
                    Toggle("开启日志", isOn: $log.enabled)
                    Toggle("记录对话内容（排查问题时用）", isOn: $log.contentEnabled)
                    Toggle("记录推理耗时", isOn: $log.performanceEnabled)
                        .disabled(!log.enabled)
                    Picker("最大日志文件大小", selection: $log.maxMB) {
                        ForEach(AppLog.sizeOptions, id: \.self) { mb in
                            Text("\(mb) MB").tag(mb)
                        }
                    }
                    LabeledContent("当前占用", value: ModelManager.format(log.totalBytes))
                    NavigationLink {
                        LogView()
                    } label: {
                        Label("查看日志", systemImage: "doc.text.magnifyingglass")
                    }
#if DEBUG || HEAR_SPEECH_REGRESSION
                    NavigationLink {
                        SpeechRegressionView()
                    } label: {
                        Label("本机语音回归测试", systemImage: "waveform.badge.magnifyingglass")
                    }
#endif
                } header: {
                    Text("语言和日志")
                }

                // MARK: 关于
                Section {
                    LabeledContent("版本", value: Self.appVersion)
                    if let revision = Bundle.main.object(forInfoDictionaryKey: "HearSourceRevision") as? String {
                        LabeledContent("源代码提交", value: String(revision.prefix(12)))
                    }
                } header: {
                    Text("关于")
                }
            }
            .onAppear {
                session.refreshHeadset()
                syncModelTab()
            }
            // 引擎换了，模型管理的页签跟着走
            // （有本地引擎 → 本地模型；都是在线 / 在线+苹果 → 云端模型）
            .onChange(of: session.asrEngine) { _, _ in syncModelTab(); checkLocalNetwork() }
            .onChange(of: session.translationEngine) { _, _ in syncModelTab(); checkLocalNetwork() }
            .onChange(of: session.voiceCloneCloud) { _, _ in syncModelTab(); checkLocalNetwork() }
            .onChange(of: session.voiceClone) { _, _ in
                syncModelTab()
                checkLocalNetwork()
            }
            // 云端模型页每 2 秒自动更新一次状态，不用手动点刷新
            .task(id: shouldRefreshCloudModels) {
                guard shouldRefreshCloudModels else { return }
                while !Task.isCancelled {
                    await session.refreshCloudStatus()
                    do { try await Task.sleep(for: .seconds(2)) }
                    catch { return }
                }
            }
            .background(
                Color.clear
                    .sheet(isPresented: $showCloudPicker) {
                        CloudFolderPicker { url in
                            showCloudPicker = false
                            if let url { cloud.setFolder(url) }
                        }
                        .ignoresSafeArea()
                    }
            )
            .sheet(isPresented: $showVoiceSampleRecorder) {
                VoiceSampleRecorderSheet()
            }
            // 授权 iCloud 云盘：先试系统的（自己就弹「允许访问 iCloud 云盘」），
            // 没有权限才让用户在文件里挑一个文件夹。
            .alert("授权 iCloud 云盘", isPresented: $askCloudAuth) {
                Button("继续") {
                    if !cloud.requestAuthorization() {
                        showCloudPicker = true
                    }
                }
                Button("以后再说", role: .cancel) {}
            } message: {
                Text("请在接下来的界面进入「iCloud 云盘」，点进一个子文件夹（例如「听见」，没有可先新建）后再点右上角「打开」完成授权。\n只需要授权一次，以后不用再管。")
            }
            // 云端模型里某一项的配置
            .sheet(item: $cloudEdit) { e in
                CloudEditSheet(target: e)
                    .environmentObject(session)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
            // 本地模型的配置窗口（下载 / 本地导入）
            .sheet(item: $localEdit, onDismiss: { applyLocalEditAction() }) { e in
                LocalModelSheet(kind: e.kind, title: e.title,
                                installed: isInstalled(e.kind),
                                detail: detailText(e.kind),
                                downloading: session.bgDownloadKind == e.kind,
                                progress: session.bgDownloadProgress,
                                gguf: ggufSelection,
                                onClearCache: { Task { await CloneCache.shared.clear() } },
                                onAction: { action in
                                    localEditAction = action
                                })
                    .environmentObject(session)
                    .presentationDetents([.medium])
                    .presentationDragIndicator(.visible)
            }
            .navigationTitle("功能设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("完成") { dismiss() } }
            }
            // 使用 UIKit UIDocumentPickerViewController：
            // 文件模式用 asCopy: true（解决 SwiftUI .fileImporter 强制 asCopy: false 导致
            // 飞牛/NAS/iCloud/第三方文件提供器里 .zip 和 .gguf 全部置灰不可选的问题）
            .background(
                Color.clear
                    .sheet(item: $importRequest) { req in
                        ModelDocumentPicker(folder: req.folder) { url in
                            importRequest = nil
                            if let url {
                                importSelectedModel(url, kind: req.kind, isTemporaryCopy: !req.folder)
                            }
                        }
                        .ignoresSafeArea()
                    }
            )
        }
        // 本地网络权限没开：弹提示告诉用户去哪儿开。
        // （挂在 NavigationStack 上：里面的 Form 上已经有一个 .alert 了，
        //   同一个视图挂两个 alert 会互相顶掉）
        .localNetworkHelp($showLocalNetworkHelp)
        // 屏幕正中的确认框：背后整页虚化
        .centerDialog(isPresented: Binding(get: { confirmKind != nil },
                                           set: { if !$0 { confirmKind = nil } }),
                      title: dialogTitle,
                      message: dialogMessage,
                      destructive: isInstalled(lastKind)) {
            if let k = confirmKind { Task { await session.redownload(k) } }
        }
    }

    /// 打开 iCloud 同步：不用让用户选目录。
    /// 数据固定放在 iCloud 云盘里的「听见」文件夹（就是 App 名字）。
    /// 只有在系统还没给过云盘权限时，下面才会多一个「授权 iCloud 云盘」的按钮（点一次就行）。
    private var cloudBinding: Binding<Bool> {
        Binding(
            get: { cloud.enabled },
            set: { on in
                cloud.enabled = on
                if on { cloud.checkFolderAccess() }
            }
        )
    }

    /// 每次打开设置都重新判断一次：模型管理该显示哪一边
    /// （引擎换了、云端模型配没配，都要跟着变，省得用户自己再点一下）
    private func syncModelTab() {
        let want = session.preferredModelTab
        if modelTab != want {
            modelTab = want
            hearLog("模型管理：默认选中\(want == 1 ? "云端模型" : "本地模型")")
        }
    }

    private var shouldRefreshCloudModels: Bool {
        modelTab == 1 && cloudEdit == nil && localEdit == nil &&
            confirmKind == nil && importRequest == nil
    }

    static func timeText(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "M月d日 HH:mm"
        return f.string(from: d)
    }

    private var asrEngineRow: some View {
        Picker("语音识别", selection: asrEngineBinding) {
            if session.appleAvailable {
                Text("本机：苹果自带").tag("apple")
            }
            Text("本机最快：SenseVoice").tag("sensevoice")
            Text("云端模型").tag("cloud")
        }
    }

    private var translationEngineRow: some View {
        Picker("文本翻译", selection: translationEngineBinding) {
            if session.appleAvailable {
                Text("本机：苹果自带").tag("apple")
            }
            Text("本机：Hy-MT2").tag("local")
            Text("云端：Hy-MT2").tag("cloud")
        }
    }

    private var voiceCloneEngineRow: some View {
        Picker("声音克隆", selection: voiceCloneEngineBinding) {
            Text("云端：Qwen3-TTS（原声克隆）").tag("qwen3")
            Text("直连：Edge-TTS（微软神经语音）").tag("edge_tts")
        }
    }

    private var asrEngineBinding: Binding<String> {
        Binding(get: { session.asrEngine },
                set: { applyASREngineSelection($0) })
    }

    private var translationEngineBinding: Binding<String> {
        Binding(get: { session.translationEngine },
                set: { applyTranslationEngineSelection($0) })
    }

    private var voiceCloneEngineBinding: Binding<String> {
        Binding(get: { session.cloudCloneModel == "edge_tts" ? "edge_tts" : "qwen3" },
                set: { applyVoiceCloneEngineSelection($0) })
    }

    private func applyASREngineSelection(_ engine: String) {
        if engine != session.asrEngine {
            session.asrEngine = engine
        }

        if engine == "sensevoice", !session.isInstalled(.senseVoice) {
            openLocalModelConfiguration(.senseVoice)
        } else if engine == "cloud", !isCloudModelConfigured(.asr) {
            openCloudModelConfiguration(.asr)
        }
    }

    private func applyTranslationEngineSelection(_ engine: String) {
        if engine != session.translationEngine {
            session.translationEngine = engine
        }

        if engine == "local", !session.isInstalled(.translation) {
            openLocalModelConfiguration(.translation)
        } else if engine == "cloud", !isCloudModelConfigured(.mt) {
            openCloudModelConfiguration(.mt)
        }
    }

    private func applyVoiceCloneEngineSelection(_ engine: String) {
        if !session.voiceCloneCloud {
            session.voiceCloneCloud = true
        }
        let target = (engine == "edge_tts") ? "edge_tts" : "qwen3"
        if session.cloudCloneModel != target {
            session.cloudCloneModel = target
        }
        // Edge-TTS 支持客户端直连微软，无需强制填写电脑端云服务地址
        if target != "edge_tts", !isCloudModelConfigured(.clone) {
            openCloudModelConfiguration(.clone)
        }
    }

    private func isCloudModelConfigured(_ model: CloudModel) -> Bool {
        if model == .asr && session.cloudASRProvider == "qwen_realtime" {
            return session.isQwenASRConfigured
        }
        if model == .asr && session.cloudASRProvider == "openai_asr" {
            return session.isOpenAIASRConfigured
        }
        return !session.cloudOwnAddress(model)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty
    }

    /// 引擎管理和模型管理共用同一个“未配置”窗口。
    /// 延迟到选择弹窗收起的下一帧再打开，避免两个模态互相抢展示。
    private func openLocalModelConfiguration(_ kind: LiveSession.ModelKind) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            localEdit = .model(kind, Self.modelRowTitle(kind))
        }
    }

    private func openCloudModelConfiguration(_ model: CloudModel) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            cloudEdit = .model(model)
        }
    }

    /// 最近一次要下载的模型（确认框收起的动画里文字不会突然变空）
    @State private var lastKind: LiveSession.ModelKind = .translation

    private var dialogTitle: String {
        return (isInstalled(lastKind) ? "重新下载" : "下载") + Self.kindTitle(lastKind) + "？"
    }

    private var dialogMessage: String {
        let size = Self.kindSize(lastKind)
        let head = isInstalled(lastKind) ? "重新下载（\(size)），下载完成后替换模型。" : "文件\(size)。"
        return head + "请连接 Wi‑Fi，下载进度显示在「模型管理」里，下载时请保持 App 在前台。"
    }

    static func kindTitle(_ kind: LiveSession.ModelKind) -> String {
        switch kind {
        case .translation: return "翻译模型（MT）"
        case .senseVoice: return "语音识别模型（SenseVoice）"
        case .voiceClone: return "声音克隆模型（ZipVoice）"
        }
    }

    static func modelRowTitle(_ kind: LiveSession.ModelKind) -> String {
        switch kind {
        case .translation: return "翻译模型（MT）"
        case .senseVoice: return "语音识别（SenseVoice）"
        case .voiceClone: return "声音克隆（ZipVoice）"
        }
    }

    static func kindSize(_ kind: LiveSession.ModelKind) -> String {
        switch kind {
        case .translation: return "约 2 GB"
        case .senseVoice: return "约 240 MB"
        case .voiceClone: return "约 163 MB"
        }
    }

    /// 例如 “1.1”
    static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "-"
    }

    /// 一种模型一行：名称 + 状态图标 + 下载/重新下载图标 + 导入图标；
    /// 下面一行是具体的模型文件名和大小，下载中显示进度
    @ViewBuilder
    private func modelRow(_ kind: LiveSession.ModelKind, title: String, icon: String,
                          status: LiveSession.ModelStatus) -> some View {
        let downloading = session.bgDownloadKind == kind
        let paused = session.isModelDownloadPaused(kind)
        let waiting = !downloading && session.bgDownloading && session.bgQueue.contains(kind)
        return modelManagementRow(title: title, icon: icon) {
            HStack(spacing: 8) {
                // 状态：已下载是绿色对勾；没配置是灰色圆圈感叹号；下载中转圈
                Group {
                    if paused {
                        Button {
                            session.resumeModelDownload(kind)
                        } label: {
                            Image(systemName: "play.circle.fill")
                        }
                        .disabled(session.bgDownloading)
                        .accessibilityLabel("继续下载")
                    } else if downloading {
                        Button {
                            session.pauseModelDownload(kind)
                        } label: {
                            ZStack {
                                DownloadProgressIcon(progress: session.bgDownloadProgress)
                                Image(systemName: "pause.fill")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(.tint)
                            }
                        }
                        .accessibilityLabel("暂停下载")
                    } else if status.installed {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .accessibilityLabel("已下载")
                    } else if waiting {
                        ProcessingDots().accessibilityLabel("等待下载")
                    } else {
                        Image(systemName: "exclamationmark.circle")
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("未下载")
                    }
                }
                .buttonStyle(.plain)
                .font(.title3)
                .frame(width: 34, height: 34)
                // 配置入口：跟"大模型 API"那一行一样，后面是"已配置 / 未配置"加一个箭头
                Button {
                    localEdit = .model(kind, title)
                } label: {
                    HStack(spacing: 4) {
                        Text(modelRowStatus(status: status,
                                            downloading: downloading,
                                            paused: paused,
                                            waiting: waiting))
                            .lineLimit(1)
                            .monospacedDigit()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func modelRowStatus(status: LiveSession.ModelStatus,
                                downloading: Bool,
                                paused: Bool,
                                waiting: Bool) -> String {
        if downloading {
            return "下载中 \(Int((session.bgDownloadProgress * 100).rounded()))%"
        }
        if paused { return "已暂停" }
        if waiting { return "等待下载" }
        return status.installed ? "已配置" : "未配置"
    }

    /// 本地模型的详情："文件名 · 大小"
    private func detailText(_ kind: LiveSession.ModelKind) -> String {
        let st: LiveSession.ModelStatus
        switch kind {
        case .translation: st = session.translationStatus
        case .senseVoice: st = session.senseStatus
        case .voiceClone: st = session.cloneStatus
        }
        return "\(st.name) · \(st.detail)"
    }

    /// 配置窗口关掉之后再做动作（免得跟窗口打架）
    private func applyLocalEditAction() {
        guard let a = localEditAction else { return }
        localEditAction = nil
        switch a {
        case .download(let k):
            if session.isModelDownloadPaused(k) {
                session.resumeModelDownload(k)
                return
            }
            lastKind = k
            confirmKind = k
        case .importFile(let k):
            importRequest = ModelImportRequest(kind: k, folder: false)
        case .importFolder(let k):
            importRequest = ModelImportRequest(kind: k, folder: true)
        }
    }

    private func importSelectedModel(_ url: URL, kind: LiveSession.ModelKind,
                                     isTemporaryCopy: Bool = false) {
        Task {
            let access = url.startAccessingSecurityScopedResource()
            defer {
                if access { url.stopAccessingSecurityScopedResource() }
                if isTemporaryCopy { try? FileManager.default.removeItem(at: url) }
            }
            var prepared: LocalModelImport.Prepared?
            do {
                let input = try await Task.detached(priority: .userInitiated) {
                    try LocalModelImport.prepare(url, for: kind)
                }.value
                prepared = input
                await session.prepareForModelImport(kind)
                switch kind {
                case .senseVoice:
                    await session.importSenseVoice(input.source)
                case .translation:
                    await session.importModel(input.source)
                case .voiceClone:
                    await session.importVoiceClone(input.source)
                }
            } catch {
                session.showToast("模型导入失败：\(error.localizedDescription)", seconds: 5)
                hearLog("模型压缩包导入失败：\(error)", .error)
            }
            if let prepared {
                LocalModelImport.cleanup(prepared)
            }
        }
    }

    @State private var inputNote: String?

    private var inputBinding: Binding<String> {
        Binding(
            get: { session.inputSource },
            set: { v in
                session.refreshHeadset()
                if v == "headset" && !session.headsetConnected {
                    inputNote = "没有检测到耳机，请先连接耳机再切换。"
                    return
                }
                inputNote = nil
                session.inputSource = v
            }
        )
    }

    private var outputBinding: Binding<AudioOutput> {
        Binding(
            get: { session.outputMode },
            set: { output in
                if !session.setAudioOutput(output) { showHeadphoneOutputHelp = true }
            }
        )
    }

    private func isInstalled(_ kind: LiveSession.ModelKind) -> Bool {
        session.isInstalled(kind)
    }

    private var ggufSelection: Binding<String> {
        Binding(
            get: { session.translationStatus.name },
            set: { name in
                if let u = session.installedGGUFs.first(where: { $0.lastPathComponent == name }) {
                    Task { await session.selectGGUF(u) }
                }
            }
        )
    }
}

/// 状态图标外面一圈不停转动的灰点：表示正在处理（下载中）
private struct ProcessingDots: View {
    @State private var spin = false

    var body: some View {
        Circle()
            .stroke(Color.secondary, style: StrokeStyle(lineWidth: 2.5, lineCap: .round, dash: [0.1, 5]))
            .frame(width: 32, height: 32)
            .rotationEffect(.degrees(spin ? 360 : 0))
            .animation(.linear(duration: 2.4).repeatForever(autoreverses: false), value: spin)
            .onAppear { spin = true }
            .accessibilityHidden(true)
    }
}

/// 下载中的动态圆环：实心进度显示已完成多少，外围短弧持续转动，
/// 让用户一眼区分“正在下载”和“暂停”。
private struct DownloadProgressIcon: View {
    let progress: Double
    @State private var spin = false

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.secondary.opacity(0.18), lineWidth: 2.5)
            Circle()
                .trim(from: 0, to: max(0.03, min(1, progress)))
                .stroke(Color.accentColor,
                        style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Circle()
                .trim(from: 0, to: 0.18)
                .stroke(Color.accentColor.opacity(0.7),
                        style: StrokeStyle(lineWidth: 2.5, lineCap: .round, dash: [1.5, 5]))
                .rotationEffect(.degrees(spin ? 360 : 0))
                .animation(.linear(duration: 1.1).repeatForever(autoreverses: false),
                           value: spin)
        }
        .frame(width: 30, height: 30)
        .onAppear { spin = true }
        .accessibilityHidden(true)
    }
}


private func cloudASRSchemeLabel(_ scheme: String, model: String) -> String {
    let suffix = model.isEmpty ? "" : "（\(model)）"
    switch scheme {
    case "sensevoice": return "云端最快：SenseVoice"
    case "whisper": return "云端最准：Whisper" + suffix
    case "sensevoice+whisper": return "云端综合：SenseVoice + Whisper" + suffix
    default: return scheme
    }
}

/// 云端模型里要配置的那一项（各模型独立配置，不再使用统一地址）
enum CloudEdit: Identifiable, Hashable {
    case model(CloudModel)

    var id: String {
        switch self {
        case .model(let m): return m.rawValue
        }
    }

    var model: CloudModel {
        switch self {
        case .model(let m): return m
        }
    }

    var title: String { model.title }
}

/// 配置窗口：各云端模型独立填地址（语音识别支持选择自建服务或阿里云百炼 Qwen3-ASR 等云端模型）
struct CloudEditSheet: View {
    @EnvironmentObject var session: LiveSession
    @Environment(\.dismiss) private var dismiss
    let target: CloudEdit

    /// 自建服务独立地址
    @State private var address: String = ""
    /// 云端语音识别提供方："self_hosted" | "qwen_realtime"
    @State private var asrProvider: String = "self_hosted"
    /// 语音识别的自建服务方案
    @State private var asrScheme = "sensevoice+whisper"
    /// 阿里云 Qwen3-ASR 地址与 API Key
    @State private var qwenEndpoint: String = ""
    @State private var qwenApiKey: String = ""
    /// 自建 Qwen3（OpenAI 兼容）地址、模型名与 API Key
    @State private var openAIBaseURL: String = ""
    @State private var openAIModel: String = ""
    @State private var openAIApiKey: String = ""

    @State private var status: String? = nil
    @State private var statusOK: Bool? = nil
    @State private var busy = false
    @State private var verificationTask: Task<Void, Never>?
    /// 本地网络权限没开：弹提示告诉用户去哪儿开
    @State private var showLocalNetworkHelp = false

    private var isQwenASR: Bool {
        target.model == .asr && asrProvider == "qwen_realtime"
    }

    private var isOpenAIASR: Bool {
        target.model == .asr && asrProvider == "openai_asr"
    }

    /// 访问口令（电脑上开了"要求口令"才填）
    private var accessTokenBinding: Binding<String> {
        Binding(
            get: { session.cloudAccessToken },
            set: { session.setCloudAccessToken($0) }
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                if target.model == .asr {
                    Section {
                        Picker("模型提供方", selection: $asrProvider) {
                            Text("自建").tag("self_hosted")
                            Text("自建 Qwen3").tag("openai_asr")
                            Text("阿里云 Qwen3-ASR").tag("qwen_realtime")
                        }
                    } header: {
                        Text("云端语音识别模型")
                    }
                }

                if isOpenAIASR {
                    Section {
                        TextField("https://asr.yueping.cc/v1", text: $openAIBaseURL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                        TextField("Qwen/Qwen3-ASR-1.7B", text: $openAIModel)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField("API Key（sk-...）", text: $openAIApiKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } header: {
                        Text("自建 Qwen3（OpenAI 兼容）")
                    } footer: {
                        Text("已默认预填地址与模型名，填入 API Key 即可使用（兼容 vLLM / OpenAI `/v1/audio/transcriptions`）。")
                    }
                } else if isQwenASR {
                    Section {
                        TextField(
                            "wss://{WorkspaceId}.cn-beijing.maas.aliyuncs.com/api-ws/v1/realtime?model=qwen3-asr-flash-realtime",
                            text: $qwenEndpoint,
                            axis: .vertical
                        )
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .lineLimit(2...4)

                        SecureField("API Key（sk-...）", text: $qwenApiKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } header: {
                        Text("阿里云 Qwen3-ASR 实时接口")
                    } footer: {
                        Text("已默认预填百炼实时语音地址，填入你的 API Key 即可使用；也可替换成 Workspace 专属地址。")
                    }

                    Section {
                        Button("填入北京标准地址（默认）") {
                            qwenEndpoint = QwenRealtimeASRClient.standardDashScopeEndpoint
                        }
                        Button("填入新加坡国际地址（海外低延迟）") {
                            qwenEndpoint = "wss://dashscope-intl.aliyuncs.com/api-ws/v1/realtime?model=qwen3-asr-flash-realtime"
                        }
                    }
                } else {
                    Section {
                        TextField("https://192.168.1.10:8000", text: $address)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                        SecureField("访问口令（可选）", text: accessTokenBinding)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                        if target.model == .asr {
                            Picker("识别方案", selection: $asrScheme) {
                                ForEach(availableSchemes, id: \.self) { scheme in
                                    Text(schemeLabel(scheme)).tag(scheme)
                                }
                            }
                            HStack {
                                Text(cloudModelInfo)
                                    .font(.caption).foregroundStyle(.secondary)
                                Spacer(minLength: 8)
                                Button("刷新") {
                                    Task { await session.refreshCloudStatus() }
                                }
                                .font(.caption)
                            }
                            if session.cloudSenseVoiceState == "没装" {
                                Text("这台电脑目前只提供 Whisper。可在电脑上运行新版启动器安装 SenseVoice。")
                                    .font(.caption).foregroundStyle(.secondary)
                            } else if session.cloudASRSchemes.isEmpty {
                                Text("还没读到电脑上的模型信息（服务可能是旧版本），先点\"刷新\"试试。")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    } header: {
                        Text("\(target.title)独立地址")
                    }

                    if session.cloudStrictMode {
                        Section {
                            VStack(alignment: .leading, spacing: 6) {
                                Label("已开启严格模式（只信任已配对的服务身份）", systemImage: "checkmark.shield")
                                    .font(.footnote.weight(.medium))
                                    .foregroundStyle(.green)
                                if !session.cloudRootFingerprint.isEmpty {
                                    Text("签发根指纹：\(session.cloudRootFingerprint)")
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                }
                            }
                            Button("解除配对并切回兼容模式", role: .destructive) {
                                session.cloudStrictMode = false
                                status = "已解除严格模式配对，切回兼容模式"
                                statusOK = nil
                                Task { await session.refreshCloudStatus() }
                            }
                        } header: {
                            Text("服务身份校验")
                        }
                    }
                }

                // 测试连接放最后
                Section {
                    HStack {
                        Button(busy ? "正在测试连接…" : "测试连接") { test() }
                            .disabled(busy)
                        if busy { ProgressView().controlSize(.small) }
                        Spacer()
                    }
                    if let s = status {
                        Text(s)
                            .font(.footnote)
                            .foregroundStyle(statusOK == true ? .green : (statusOK == false ? .red : .secondary))
                            .lineLimit(4)
                    }
                }
            }
            .navigationTitle("配置 · \(target.title)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        if isQwenASR || isOpenAIASR || !verifySpecialAddress(save: true) {
                            save()
                            dismiss()
                        }
                    }
                    .disabled(busy)
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .onAppear {
                let m = target.model
                address = normalized(session.cloudOwnAddress(m))
                if m == .asr {
                    asrProvider = session.cloudASRProvider
                    asrScheme = session.cloudASRScheme
                    let savedEp = session.qwenASREndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
                    qwenEndpoint = savedEp.isEmpty ? QwenRealtimeASRClient.standardDashScopeEndpoint : savedEp
                    qwenApiKey = session.qwenASRApiKey
                    let savedOB = session.openAIASRBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
                    openAIBaseURL = savedOB.isEmpty ? OpenAIASRClient.defaultBaseURL : savedOB
                    let savedOM = session.openAIASRModel.trimmingCharacters(in: .whitespacesAndNewlines)
                    openAIModel = savedOM.isEmpty ? OpenAIASRClient.defaultModel : savedOM
                    openAIApiKey = session.openAIASRApiKey
                    fixSchemeIfNeeded()
                    if asrProvider == "self_hosted", !address.isEmpty {
                        Task { await session.refreshCloudStatus() }
                    }
                }
            }
            .onChange(of: session.cloudASRSchemes) { _, _ in fixSchemeIfNeeded() }
            .onChange(of: session.cloudSenseVoiceState) { _, _ in fixSchemeIfNeeded() }
            .onDisappear { verificationTask?.cancel() }
            .localNetworkHelp($showLocalNetworkHelp)
        }
    }

    private var availableSchemes: [String] {
        let s = session.cloudASRSchemes
        if !s.isEmpty { return s }
        return ["sensevoice", "whisper", "sensevoice+whisper"]
    }

    private func schemeLabel(_ scheme: String) -> String {
        cloudASRSchemeLabel(scheme, model: session.cloudASRModelName)
    }

    private var cloudModelInfo: String {
        var parts: [String] = []
        if !session.cloudASRModelName.isEmpty { parts.append("Whisper（\(session.cloudASRModelName)）") }
        if session.cloudSenseVoiceState == "就绪" { parts.append("SenseVoice") }
        if parts.isEmpty { return "电脑上的模型：还不知道" }
        return "电脑上的模型：" + parts.joined(separator: " + ")
    }

    private func fixSchemeIfNeeded() {
        let list = session.cloudASRSchemes
        guard !list.isEmpty else { return }
        if list.contains(asrScheme) { return }
        asrScheme = list.contains("sensevoice+whisper") ? "sensevoice+whisper" : (list.first ?? asrScheme)
        hearLog("云端识别：电脑上只支持 \(list.joined(separator: "、"))，改用 \(asrScheme)")
    }

    private func normalized(_ s: String) -> String {
        CloudClient.cleanURL(s)
    }

    private func save() {
        let m = target.model
        if m == .asr {
            session.cloudASRProvider = asrProvider
            if asrProvider == "qwen_realtime" {
                let ep = qwenEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
                session.qwenASREndpoint = ep.isEmpty ? QwenRealtimeASRClient.standardDashScopeEndpoint : ep
                session.qwenASRApiKey = qwenApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
                return
            }
            if asrProvider == "openai_asr" {
                let b = openAIBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
                let mdl = openAIModel.trimmingCharacters(in: .whitespacesAndNewlines)
                session.openAIASRBaseURL = b.isEmpty ? OpenAIASRClient.defaultBaseURL : b
                session.openAIASRModel = mdl.isEmpty ? OpenAIASRClient.defaultModel : mdl
                session.openAIASRApiKey = openAIApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
                return
            }
            session.cloudASRScheme = asrScheme
        }
        let v = normalized(address)
        address = v
        session.setCloudOwnAddress(m, v)
        Task { await session.refreshCloudStatus() }
    }

    private func test() {
        if isOpenAIASR {
            let base = openAIBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            let mdl = openAIModel.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = openAIApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !base.isEmpty, !mdl.isEmpty else {
                status = "请先填写 Base URL 与模型名"
                statusOK = false
                return
            }
            busy = true
            status = nil
            statusOK = nil
            Task {
                do {
                    let msg = try await OpenAIASRClient.testConnection(baseURL: base, apiKey: key, model: mdl)
                    busy = false
                    status = "✅ \(msg)"
                    statusOK = true
                } catch {
                    busy = false
                    status = "❌ \(error.localizedDescription)"
                    statusOK = false
                }
            }
            return
        }
        if isQwenASR {
            let ep = qwenEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = qwenApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !ep.isEmpty, !key.isEmpty else {
                status = "请先填写地址与 API Key"
                statusOK = false
                return
            }
            busy = true
            status = nil
            statusOK = nil
            Task {
                do {
                    let msg = try await QwenRealtimeASRClient.testConnection(endpoint: ep, apiKey: key)
                    busy = false
                    status = "✅ \(msg)"
                    statusOK = true
                } catch {
                    busy = false
                    status = "❌ \(error.localizedDescription)"
                    statusOK = false
                }
            }
            return
        }

        if verifySpecialAddress(save: false) { return }
        busy = true
        status = nil
        statusOK = nil
        let own = normalized(address)
        if own != address.trimmingCharacters(in: .whitespacesAndNewlines) {
            address = own
        }
        let model = target.model
        Task {
            if own.isEmpty {
                busy = false
                status = "还没填地址"
                statusOK = false
                return
            }
            let d = await CloudClient.diagnose(address: own, testingEnteredAddress: true)
            var text = d.text
            let ok = CloudClient.looksConnected(text)
            if let info = d.service {
                let readiness: CloudModelReadiness
                if info.kind == .aggregator {
                    readiness = CloudModelReadiness(reported: info.health[model.rawValue],
                                                    ready: info.health["\(model.rawValue)_ready"])
                } else {
                    readiness = model == .asr ? .unknown
                        : CloudModelReadiness(reported: info.health["status"], ready: nil)
                }
                text += "\n\(model.title) \(readiness.rawValue)"
            }
            busy = false
            status = text
            statusOK = ok
            if d.localNetworkDenied { showLocalNetworkHelp = true }
        }
    }

    private func verifySpecialAddress(save: Bool) -> Bool {
        guard address.contains("#") else { return false }
        let pairing: CloudPairingAddress
        do {
            guard let parsed = try CloudPairingAddress.parse(address) else {
                throw CloudPairingAddress.InvalidAddress()
            }
            pairing = parsed
        } catch {
            status = error.localizedDescription
            statusOK = false
            return true
        }
        guard !busy else { return true }
        busy = true
        status = nil
        statusOK = nil
        let model = target.model
        verificationTask = Task {
            defer { busy = false }
            do {
                let root = try await CloudClient.verifyPairingAddress(pairing)
                try Task.checkCancellation()
                if save {
                    session.connectVerifiedCloudAddress(pairing.address, root: root)
                    session.setCloudOwnAddress(model, pairing.address)
                    Task { await session.refreshCloudStatus() }
                    dismiss()
                } else {
                    status = "连接正常，已核验服务身份"
                    statusOK = true
                }
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled {
                    status = error.localizedDescription
                    statusOK = false
                }
            }
        }
        return true
    }
}

// MARK: - 本地模型的配置窗口

/// 要配置哪个本地模型
enum LocalEdit: Identifiable, Hashable {
    case model(LiveSession.ModelKind, String)

    var id: String {
        switch self {
        case .model(let k, _): return String(describing: k)
        }
    }
    var kind: LiveSession.ModelKind {
        switch self {
        case .model(let k, _): return k
        }
    }
    var title: String {
        switch self {
        case .model(_, let t): return t
        }
    }
}

/// 配置窗口里选了什么
enum LocalEditAction {
    case download(LiveSession.ModelKind)
    case importFile(LiveSession.ModelKind)
    case importFolder(LiveSession.ModelKind)
}

struct ModelImportRequest: Identifiable {
    let id = UUID()
    let kind: LiveSession.ModelKind
    let folder: Bool
}

/// UIKit 文档选择器：文件导入使用 asCopy: true，确保本地/iCloud/NAS/第三方网盘中的 .zip 与 .gguf 均可点选
private struct ModelDocumentPicker: UIViewControllerRepresentable {
    let folder: Bool
    let onFinish: (URL?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let vc: UIDocumentPickerViewController
        if folder {
            vc = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        } else {
            let gguf = UTType(filenameExtension: "gguf") ?? .data
            vc = UIDocumentPickerViewController(
                forOpeningContentTypes: [gguf, .zip, .archive, .data, .content, .item],
                asCopy: true
            )
        }
        vc.allowsMultipleSelection = false
        vc.delegate = context.coordinator
        return vc
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onFinish: (URL?) -> Void
        private var finished = false

        init(onFinish: @escaping (URL?) -> Void) { self.onFinish = onFinish }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard !finished else { return }
            finished = true
            onFinish(urls.first)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            guard !finished else { return }
            finished = true
            onFinish(nil)
        }
    }
}

/// 本地模型的配置：下载 / 重新下载、本地导入
struct LocalModelSheet: View {
    @EnvironmentObject var session: LiveSession
    @Environment(\.dismiss) private var dismiss
    let kind: LiveSession.ModelKind
    let title: String
    /// 已经下载或导入过
    let installed: Bool
    /// 已有模型的详情："文件名 · 大小"
    let detail: String
    let downloading: Bool
    let progress: Double
    /// 翻译模型：装了好几个 .gguf 时选一个
    let gguf: Binding<String>
    /// 声音克隆：清缓存
    let onClearCache: () -> Void
    /// 选择的动作（下载 / 导入文件 / 导入文件夹）
    let onAction: (LocalEditAction) -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if installed {
                        // 已经有模型了：最上面写清楚是哪个、多大
                        LabeledContent("本地模型") {
                            Text(detail)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    if session.isModelDownloadPaused(kind) {
                        Text("已暂停").foregroundStyle(.secondary)
                    } else if downloading {
                        HStack(spacing: 8) {
                            DownloadProgressIcon(progress: progress)
                            Text("正在下载")
                            Text(String(format: "%.0f%%", progress * 100))
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                    if kind == .translation, session.installedGGUFs.count > 1 {
                        Picker("使用的翻译模型", selection: gguf) {
                            ForEach(session.installedGGUFs, id: \.self) { url in
                                Text(url.lastPathComponent).tag(url.lastPathComponent)
                            }
                        }
                    }
                } header: {
                    Text(title)
                } footer: {
                    Text(kind == .translation
                         ? "本地导入：可选择 .gguf 模型文件或包含 .gguf 的 ZIP 压缩包。"
                         : "本地导入：可直接导入 ZIP 压缩包，或导入已解压的模型文件夹。")
                }

                Section {
                    Button {
                        onAction(.download(kind))
                        dismiss()
                    } label: {
                        Label(session.isModelDownloadPaused(kind) ? "继续下载" : (installed ? "重新下载" : "下载"),
                              systemImage: installed ? "arrow.clockwise" : "arrow.down.circle")
                    }
                    .disabled(session.bgDownloading)
                    if kind == .translation {
                        Button {
                            onAction(.importFile(kind))
                            dismiss()
                        } label: {
                            Label(installed ? "重新导入 (.gguf / .zip)" : "本地导入 (.gguf / .zip)",
                                  systemImage: "square.and.arrow.up")
                        }
                    } else {
                        Button {
                            onAction(.importFile(kind))
                            dismiss()
                        } label: {
                            Label(installed ? "重新导入 ZIP 压缩包" : "导入 ZIP 压缩包",
                                  systemImage: "doc.zipper")
                        }
                        Button {
                            onAction(.importFolder(kind))
                            dismiss()
                        } label: {
                            Label(installed ? "重新导入模型文件夹" : "导入模型文件夹",
                                  systemImage: "folder")
                        }
                    }
                    if kind == .voiceClone {
                        Button("清空声音克隆缓存", role: .destructive) {
                            onClearCache()
                        }
                    }
                }
            }
            .navigationTitle("配置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }
}


// MARK: - 模型管理的页签

/// "本地模型 / 云端模型" 两个页签
///
/// 自己画，不用系统的分段控件：
///   - 高度可以自己定（比系统默认高一点，好点得着）
///   - 字号用 .body，跟界面里其它文字一样大（系统的分段控件字偏小，看着不统一）
///   - 深色模式下也是浅色圆角块，不会变成黑块
struct ModelTabBar: View {
    @Binding var selection: Int
    let titles: [String]
    @Environment(\.colorScheme) private var scheme

    /// 整条页签的底色
    private var trackColor: Color {
        scheme == .dark ? Color(white: 0.13) : Color(white: 0.92)
    }
    /// 选中那一块的底色
    private var pillColor: Color {
        scheme == .dark ? Color(white: 0.32) : Color.white
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(titles.indices, id: \.self) { i in
                Text(titles[i])
                    .font(.body)
                    .foregroundStyle(i == selection ? Color.primary : Color.secondary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 37)
                    .background(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(i == selection ? pillColor : Color.clear)
                            .shadow(color: Color.black.opacity(i == selection && scheme != .dark ? 0.12 : 0),
                                    radius: 1, x: 0, y: 0.5)
                    )
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(.easeOut(duration: 0.15)) { selection = i }
                    }
                    .accessibilityLabel(titles[i])
                    .accessibilityAddTraits(.isButton)
                    .accessibilityValue(i == selection ? "已选中" : "")
            }
        }
        .padding(2)
        // 弧度跟"模型管理"那一整块的圆角一致
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(trackColor))
    }
}
