import SwiftUI

struct SettingsView: View {
    @Environment(AppState.self) private var app
    @State private var confirmLogout = false

    var body: some View {
        @Bindable var bindableApp = app
        NavigationStack {
            ScrollView {
                GlassEffectContainer(spacing: 18) {
                    VStack(spacing: 18) {
                        accountCard
                        GlassCard {
                            VStack(alignment: .leading, spacing: 16) {
                                SectionTitle(icon: "person.fill", title: "个人参数")
                                Stepper("年龄 \(app.profile.age) 岁",
                                        value: $bindableApp.profile.age, in: 12...100)
                                Picker("性别（负荷公式）", selection: $bindableApp.profile.sex) {
                                    ForEach(UserProfile.Sex.allCases, id: \.self) { sex in
                                        Text(sex.displayName).tag(sex)
                                    }
                                }
                                .pickerStyle(.segmented)
                                Stepper("睡眠需求 \(formatMinutes(app.profile.sleepNeedMin))",
                                        value: $bindableApp.profile.sleepNeedMin,
                                        in: 360...600, step: 15)
                                HStack {
                                    Text("最大心率")
                                    Spacer()
                                    Text("\(app.profile.maxHr) bpm")
                                        .foregroundStyle(.secondary)
                                }
                                Text("最大心率按 Tanaka 公式 208 − 0.7 × 年龄推估；知道实测值时可在代码中设置 customMaxHr。")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        GlassCard {
                            VStack(alignment: .leading, spacing: 10) {
                                SectionTitle(icon: "lock.shield.fill", title: "隐私")
                                Text("小米密码从不保存；登录凭证存放在本机钥匙串（仅限此设备），健康数据仅保存在本机，不经过任何中继服务器。")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                Text("算法参考开源项目 miband-pulse（CC BY-NC-SA 4.0）。本应用不是医疗器械，指标仅供自我追踪参考。")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        Button(role: .destructive) {
                            confirmLogout = true
                        } label: {
                            Text(app.snapshot.isDemo ? "退出演示" : "退出登录并清除本机数据")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .frame(height: 54)
                        }
                        .buttonStyle(.glass)
                        .tint(Palette.coral)
                    }
                    .padding(.horizontal, 18)
                    .padding(.bottom, 28)
                }
            }
            .background { AuroraBackground() }
            .navigationTitle("设置")
            .confirmationDialog("确定退出吗？本机缓存的健康数据会被清除。",
                                isPresented: $confirmLogout,
                                titleVisibility: .visible) {
                Button("退出并清除", role: .destructive) { app.logout() }
                Button("取消", role: .cancel) {}
            }
        }
    }

    private var accountCard: some View {
        GlassCard(tint: Palette.mint) {
            HStack(spacing: 14) {
                Image(systemName: app.snapshot.isDemo
                      ? "sparkles" : "person.crop.circle.fill")
                    .font(.title2)
                    .foregroundStyle(Palette.mint)
                    .frame(width: 52, height: 52)
                    .glassEffect(.regular.tint(Palette.mint.opacity(0.22)), in: .circle)
                VStack(alignment: .leading, spacing: 3) {
                    Text(app.snapshot.isDemo ? "演示模式" : "小米运动健康账号")
                        .font(.headline)
                    Text(accountDetail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if !app.snapshot.isDemo {
                    Button {
                        Task { await app.sync() }
                    } label: {
                        if app.isSyncing { ProgressView() }
                        else { Image(systemName: "arrow.clockwise") }
                    }
                    .buttonStyle(.glass)
                    .disabled(app.isSyncing)
                }
            }
        }
    }

    private var accountDetail: String {
        var parts: [String] = []
        if let model = app.snapshot.deviceModel { parts.append(model) }
        parts.append("区域 \(app.snapshot.region.displayName)")
        if let synced = app.snapshot.syncedAt {
            let formatter = DateFormatter()
            formatter.dateFormat = "M月d日 HH:mm"
            parts.append("同步于 \(formatter.string(from: synced))")
        }
        return parts.joined(separator: " · ")
    }
}
