# Gamma 内购解锁

Gamma 2.0.2（`com.Spookysoft.gamma`）的 Pro / Supporter 解锁 dylib。

## 这是什么

一个注入式 tweak，通过 hook `NSUserDefaults` 与 `SKPaymentQueue` 解锁 Gamma 的付费功能。

**解锁内容**
- 去广告
- 7z / RAR / ECM 文件导入
- DeepLinks
- 金手指（Cheat Codes）
- 2x 以上增强分辨率
- Gamma Pro 界面配色自定义

**Supporter 档位**：GREAT / FANTASTIC / INCREDIBLE / GOAT（全部视为已激活）

## 工作原理

Gamma 的购买状态最终都落在 `NSUserDefaults`。本 tweak 在 dylib 加载时：

1. 把所有 Pro 相关 key 写入 `YES`
2. swizzle `NSUserDefaults` 的 `boolForKey:` / `objectForKey:` / `integerForKey:` / `doubleForKey:`，对 Pro key 恒返回已解锁值
3. swizzle `setBool:forKey:` / `removeObjectForKey:`，阻止 App 把这些标记改回去或删掉
4. swizzle `SKPaymentQueue addPayment:`，吞掉真实支付请求，不弹 Apple 支付框

涉及的 key（从二进制 `registerDefaults` 的 Swift 内联小字符串解出）：

```
gammaIsPro                  BOOL
gammaIsSupporter            BOOL
did_purchase_pro            BOOL
did_purchase_subscription   BOOL
gammaTimeKey                INT
gammaUseCounter             INT
last_pro_screen_app_run     INT
```

## 获取 dylib

推送到 GitHub 后，Actions 会自动编译。到仓库的 **Actions** 页面 → 最新一次 `build-dylib` → 下载 `GammaUnlock-dylib` artifact，解压得到 `GammaUnlock.dylib`。

也可以手动触发：Actions → build-dylib → Run workflow。

## 安装

### 方式 A：TrollFools（推荐，不用重打包 IPA）

1. 手机上装 **TrollFools**（TrollStore 生态里的注入工具）
2. 把 `GammaUnlock.dylib` 传到手机
3. 打开 TrollFools → 选 **Gamma** → **注入** → 选 dylib
4. 重启 Gamma

### 方式 B：直接注入 IPA 后重装

在 macOS 上：

```bash
unzip 呵呵呵英雄.ipa -d gamma_work
cp GammaUnlock.dylib gamma_work/Payload/Gamma.app/

# 给主二进制加 LC_LOAD_DYLIB
insert_dylib --strip-codesig --inplace \
  @executable_path/GammaUnlock.dylib \
  gamma_work/Payload/Gamma.app/Gamma

cd gamma_work && zip -qr ../Gamma_unlocked.ipa Payload
```

然后 TrollStore 安装 `Gamma_unlocked.ipa`。

## 验证

装好后打开 Gamma：

- 设置里应显示 **Gamma Pro 已激活**
- 不再出现广告
- 导入菜单里 7z / RAR / ECM 可用
- 主菜单金手指入口可进

如果没生效，看设备日志：

```bash
idevicesyslog | grep GammaUnlock
```

应该能看到 `[GammaUnlock] all hooks installed`。

## 注意事项

- 需要 TrollStore 环境（签名绕过）
- 装之前先卸载原版 Gamma，同 bundle id 会冲突
- 仅 arm64，iOS 15.0+
- Gamma 更新版本后 key 名可能变化，需要重新分析

## 免责

仅供个人学习研究。使用前请自行评估风险。
