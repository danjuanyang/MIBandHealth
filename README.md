# MIBandHealth

原生 SwiftUI + iOS 26 Liquid Glass 的小米手环健康 App。登录与算法参考开源项目
[miband-pulse](https://github.com/chiehmin/miband-pulse)（CC BY-NC-SA 4.0，见
[NOTICE.md](NOTICE.md)），UI 为全新设计。

## 功能

- **今日**：恢复度圆环（夜间 HRV 45% / 静息心率 30% / 睡眠 25%，对照 60 天
  个人基线）、身体异常雷达、建议负荷区间、Banister TRIMP 心血管负荷与
  Zone 1–5、睡眠分期图、全天心率曲线
- **趋势**：7/30/60 天恢复度与负荷、HRV 与静息心率、睡眠时长，
  今日 vs 7 天 vs 30 天多期对比
- **活动**：训练平衡 ACWR（EWMA）、每周 Z2+ 有氧分钟、VO₂ max 推估
  （户外跑 ACSM 公式）、运动记录与心率区间分布
- **设置**：年龄 / 性别 / 睡眠需求等个人参数、账号与区域、隐私说明

## 登录（最麻烦的部分）

小米 Passport 登录完整移植，处理了参考项目踩过的所有坑：

1. 64 位 `nonce` 从原始响应文本提取，绝不经过 JSON 数字（精度丢失会导致
   `clientSign` 校验失败）
2. 单值认证 Cookie（`identity_session` / `ick` / `step1Token` /
   `passToken` / `userId` / `cUserId`）新值驱逐旧的 host-only 条目，
   否则 OTP 永远返回 `code 2`
3. `/identity/list` 每个 OTP 会话只调用一次（重复调用会轮换
   `identity_session` 使已发送验证码失效）
4. 图形验证码（87001）：密码登录与 OTP 发送两条路径都支持；
   OTP 自动发送时单通道触发验证码会先尝试另一通道
5. OTP 验证后五段式凭证换取兜底，包括
   “Xiaomi Account - Tips” HTML 中转页的立即重试
6. STS 换 token 使用独立 Cookie Jar；`passToken` 续期校验
   `re-pass-token`；区域自动探测六个分片取数据最新者
   （注册国家 ≠ 数据分片）
7. 手动重定向、禁用系统 Cookie 存储、域名白名单拦截；
   密码从不落盘，凭证存钥匙串（仅限本机）

## 运行

需要 Xcode 26 / iOS 26。

```bash
open MIBandHealth.xcodeproj
```

在 Xcode 中选择你的开发团队（Signing & Capabilities），
选 iPhone 模拟器或真机运行即可。也可以用 XcodeGen 重新生成工程：

```bash
brew install xcodegen && xcodegen generate
```

首次打开可以点「先看看演示数据」预览完整 UI（60 天模拟数据），
或直接登录小米账号同步真实数据。

## 结构

```
MIBandHealth/
  App/        入口与 AppState（登录状态机、同步、续期重试）
  Design/     Liquid Glass 主题（极光背景、玻璃卡片、分数圆环）
  Features/   登录 / 今日 / 趋势 / 活动 / 设置
  Core/
    MiAuthService.swift   Passport 登录、验证码、OTP、STS、续期
    MiHTTP.swift          手动重定向传输 + Cookie Jar + Passport JSON
    MiCrypto.swift        MD5/SHA、Skipped-RC4、加密请求签名
    MiDataClient.swift    加密数据客户端、分页分块、区域探测
    MiParsers.swift       睡眠/HRV/血氧/压力/步数/运动解析与去重
    HealthAnalytics.swift 恢复度、负荷、睡眠分、异常雷达、ACWR、VO₂ max
    KeychainStore.swift   钥匙串凭证 + 本机快照缓存
    DemoData.swift        演示数据
MIBandHealthTests/        加密向量、解析陷阱、算法单测
```

## 隐私与免责声明

健康数据仅在手机与小米官方服务器之间流动，不经过任何中继服务器，
不含遥测。凭证存放在 iOS 钥匙串（`ThisDeviceOnly`），快照缓存排除
iCloud 备份。本应用不是医疗器械，指标仅供自我追踪参考。
