import SwiftUI

struct LoginView: View {
    @Environment(AppState.self) private var app
    @State private var username = ""
    @State private var password = ""
    @State private var captchaCode = ""
    @State private var otpCode = ""
    @FocusState private var focused: Field?

    private enum Field { case username, password, captcha, otp }

    var body: some View {
        ZStack {
            AuroraBackground()
            ScrollView {
                VStack(spacing: 26) {
                    header
                    GlassEffectContainer(spacing: 18) {
                        VStack(spacing: 18) {
                            switch app.phase {
                            case .captcha(let image):
                                captchaCard(image: image, isOTP: false)
                            case .otp(let channels, let active, let masked,
                                      let sent, let captchaImage):
                                otpCard(channels: channels, active: active,
                                        masked: masked, sent: sent,
                                        captchaImage: captchaImage)
                            default:
                                credentialsCard
                            }
                        }
                    }
                    if let status = app.statusMessage {
                        Label(status, systemImage: "info.circle")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    if let error = app.errorMessage {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(Palette.coral)
                            .multilineTextAlignment(.center)
                    }
                    privacyNote
                }
                .padding(.horizontal, 22)
                .padding(.top, 54)
                .padding(.bottom, 36)
            }
        }
    }

    private var header: some View {
        VStack(spacing: 14) {
            Image(systemName: "waveform.path.ecg")
                .font(.system(size: 40, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 88, height: 88)
                .glassEffect(.regular.tint(Palette.mint.opacity(0.55)),
                             in: .rect(cornerRadius: 28))
            Text("MIBandHealth")
                .font(.system(.largeTitle, design: .rounded).weight(.bold))
            Text("小米手环的恢复、负荷与睡眠洞察\n数据只在你的手机与小米云端之间流动")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
    }

    private var credentialsCard: some View {
        VStack(spacing: 16) {
            field(icon: "person.crop.circle", placeholder: "小米账号（邮箱 / 手机号 / ID）",
                  text: $username, field: .username)
                .textContentType(.username)
                .keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            HStack(spacing: 12) {
                Image(systemName: "lock.fill")
                    .foregroundStyle(.secondary)
                    .frame(width: 22)
                SecureField("小米账号密码", text: $password)
                    .textContentType(.password)
                    .focused($focused, equals: .password)
                    .submitLabel(.go)
                    .onSubmit { submitLogin() }
            }
            .padding(.horizontal, 18)
            .frame(height: 56)
            .glassEffect(.regular.interactive(), in: .capsule)

            Button(action: submitLogin) {
                HStack(spacing: 8) {
                    if app.isBusy { ProgressView() }
                    Text(app.isBusy ? "正在登录…" : "登录小米账号")
                        .font(.headline)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 54)
            }
            .buttonStyle(.glassProminent)
            .tint(Palette.mint)
            .disabled(app.isBusy || username.isEmpty || password.isEmpty)

            Button("先看看演示数据") { app.enterDemo() }
                .font(.subheadline.weight(.medium))
                .buttonStyle(.glass)
        }
        .glassCard(radius: 32)
    }

    private func field(icon: String, placeholder: String,
                       text: Binding<String>, field: Field) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(.secondary)
                .frame(width: 22)
            TextField(placeholder, text: text)
                .focused($focused, equals: field)
        }
        .padding(.horizontal, 18)
        .frame(height: 56)
        .glassEffect(.regular.interactive(), in: .capsule)
    }

    private func captchaCard(image: Data, isOTP: Bool) -> some View {
        VStack(spacing: 16) {
            Label("图形验证码", systemImage: "shield.lefthalf.filled")
                .font(.headline)
            if let uiImage = UIImage(data: image) {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFit()
                    .frame(height: 64)
                    .clipShape(.rect(cornerRadius: 14))
            }
            field(icon: "character.cursor.ibeam", placeholder: "输入图片中的字符",
                  text: $captchaCode, field: .captcha)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button {
                Task {
                    if isOTP {
                        await app.sendOTP(captchaCode: captchaCode)
                    } else {
                        await app.submitCaptcha(captchaCode)
                    }
                    captchaCode = ""
                }
            } label: {
                Text(isOTP ? "确认并发送验证码" : "确认并继续登录")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .frame(height: 54)
            }
            .buttonStyle(.glassProminent)
            .tint(Palette.mint)
            .disabled(app.isBusy || captchaCode.isEmpty)
            Button("取消，重新登录") { app.cancelLogin() }
                .buttonStyle(.glass)
        }
        .glassCard(radius: 32)
    }

    private func otpCard(channels: [MiOTPChannel], active: MiOTPChannel,
                         masked: String, sent: Bool,
                         captchaImage: Data?) -> some View {
        VStack(spacing: 16) {
            Label("两步验证", systemImage: "envelope.badge.shield.half.filled")
                .font(.headline)
            Text(masked.isEmpty
                 ? "验证码将发送到你的\(active.displayName)"
                 : "验证码\(sent ? "已发送" : "将发送")到 \(masked)")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            if channels.count > 1 {
                Picker("验证方式", selection: Binding(
                    get: { active },
                    set: { channel in
                        Task { await app.sendOTP(channel: channel) }
                    })) {
                    ForEach(channels) { channel in
                        Text(channel.displayName).tag(channel)
                    }
                }
                .pickerStyle(.segmented)
            }

            if let captchaImage {
                if let uiImage = UIImage(data: captchaImage) {
                    Image(uiImage: uiImage)
                        .resizable()
                        .scaledToFit()
                        .frame(height: 64)
                        .clipShape(.rect(cornerRadius: 14))
                }
                field(icon: "character.cursor.ibeam",
                      placeholder: "先输入图形验证码",
                      text: $captchaCode, field: .captcha)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button {
                    Task {
                        await app.sendOTP(captchaCode: captchaCode)
                        captchaCode = ""
                    }
                } label: {
                    Text("确认并发送验证码")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .frame(height: 54)
                }
                .buttonStyle(.glassProminent)
                .tint(Palette.mint)
                .disabled(app.isBusy || captchaCode.isEmpty)
            } else {
                field(icon: "number", placeholder: "6 位验证码",
                      text: $otpCode, field: .otp)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                Button {
                    Task { await app.verifyOTP(code: otpCode) }
                } label: {
                    HStack(spacing: 8) {
                        if app.isBusy { ProgressView() }
                        Text("验证并登录").font(.headline)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 54)
                }
                .buttonStyle(.glassProminent)
                .tint(Palette.mint)
                .disabled(app.isBusy || otpCode.count < 4)

                Button(sent ? "重新发送验证码" : "发送验证码") {
                    Task { await app.sendOTP(channel: active) }
                }
                .buttonStyle(.glass)
                .disabled(app.isBusy)
            }

            Button("取消，重新登录") { app.cancelLogin() }
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .glassCard(radius: 32)
    }

    private var privacyNote: some View {
        VStack(spacing: 6) {
            Label("密码不会被保存", systemImage: "lock.shield")
                .font(.footnote.weight(.semibold))
            Text("登录凭证加密存放在本机钥匙串，健康数据仅保存在本机。\n本应用不是医疗器械。")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
    }

    private func submitLogin() {
        guard !username.isEmpty, !password.isEmpty else { return }
        let user = username
        let pass = password
        password = ""
        Task { await app.login(username: user, password: pass) }
    }
}
