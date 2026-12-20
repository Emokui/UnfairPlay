<p align="center">
  <img src="UnfairPlayDesk/Assets/AppIcon.png" width="88" alt="UnfairPlay 图标">
</p>
<h1 align="center">UnfairPlay</h1>
<p align="center">在 Mac 上查找 App Store 应用、下载历史版本、在本机解密与验证 IPA，以及进行 3u AirFair 授权同步与 c1f2 永久签名直装。</p>
<p align="center">
  <strong>1.6.4（构建 70，源码版）</strong> · Apple 芯片 Mac · 最低部署目标 macOS 14.0
</p>
<p align="center">
  <a href="https://github.com/Emokui/UnfairPlay/releases/latest"><strong>下载最新已发布版本</strong></a>
  · <a href="UnfairPlayDesk/CHANGELOG.md">更新说明</a>
  · <a href="#从源码构建">从源码构建</a>
</p>

## 界面预览

以下截图由本地 SwiftUI 界面渲染，使用虚构账户、示例搜索结果和空文件夹。

### 搜索与下载

切换 App Store 地区，按应用名称、App ID 或链接搜索，再选择可用的历史版本。已下载的 IPA 可在 Finder 中定位或通过 AirDrop 发出。

<p align="center">
  <a href="docs/screenshots/search-and-download.png">
    <img src="docs/screenshots/search-and-download.png" width="800" alt="UnfairPlay 搜索与下载页，展示英国区的应用搜索结果">
  </a>
</p>

| 账户与模型 | 解密与验证 |
| :--- | :--- |
| [<img src="docs/screenshots/account-and-model.png" width="400" alt="UnfairPlay 账户与模型页，展示登录状态和模型初始化">](docs/screenshots/account-and-model.png) | [<img src="docs/screenshots/decrypt-and-verify.png" width="400" alt="UnfairPlay 解密与验证页，展示默认下载文件夹和 IPA 拖放区">](docs/screenshots/decrypt-and-verify.png) |
| 在独立档案中管理 Apple 账户、商店地区与对应模型。 | 从下载目录选择或拖入 IPA，查看加密状态，再批量解密或验证。 |

## 安装与使用

1. 从 [GitHub Releases](https://github.com/Emokui/UnfairPlay/releases/latest) 下载并打开 DMG，将 **UnfairPlay.app** 拖入 **Applications**。
2. 在「账户与模型」添加 Apple 账户。搜索无需登录，下载使用当前账户的 App Store 许可。
3. 处理本机 IPA 前，在对应账户中导入或初始化模型。模型通过校验后，进入「解密与验证」选择文件。

安装包自带所需工具，默认使用 ad-hoc 签名。各系统的验证范围见 [兼容性说明](UnfairPlayDesk/COMPATIBILITY.md)。

### 设备与永签 / 局域网安装

- **设备与永签（3u AirFair + c1f2 永久签名）**：使用本机已导入或初始化的账户模型，将未解密的原始加密 IPA 离线重个性化为通用 `c1f2` 许可（`e3cfae50:00000002`），保持 Mach-O 二进制与 Apple 原始代码签名字节不变；通过 USB / Wi-Fi 连接已解锁并信任此 Mac 的 iPhone 或 iPad，同步 3u AirFair Keybag 授权后即可免开发者证书重签直接安装。[详细流程及外部服务隐私说明](UnfairPlayDesk/README.md#设备与永签3u-airfair-与-c1f2)
- **局域网扫码安装**：在下载记录中点击二维码图标，或单选本地 IPA 并点「一键安装」。请使用可信网络。安装清单由第三方服务生成，IPA 在局域网中通过 HTTP 传输。[使用方法及隐私说明](UnfairPlayDesk/README.md#一键安装)

## 从源码构建

需要 Apple 芯片 Mac、Xcode Command Line Tools、Python 3 和 Go 1.26.5 或更新版本。下载源码或克隆仓库后，在仓库根目录运行：

```sh
cd UnfairPlayDesk
./build.sh
```

构建会在仓库根目录生成 `UnfairPlay-1.6.4.app`。本地构建与 GitHub 已发布版本独立。在同一项目目录运行 `./test.sh` 可执行回归测试，运行 `./package-dmg.sh` 可生成版本化的安装镜像及对应的 SHA-256 校验清单。

浏览 [界面与辅助工具](UnfairPlayDesk/Sources/)、[测试](UnfairPlayDesk/Tests/) 和 [Go 源码](UnfairPlayDesk/Vendor/)，或查看 [构建参数与 Go 测试说明](UnfairPlayDesk/README.md#编译与测试)。

## 致谢与许可

IPA 处理工具来自 [DrWhax/unfairplay](https://github.com/DrWhax/unfairplay)。账户与下载工具基于 [majd/ipatool](https://github.com/majd/ipatool)。3u AirFair Keybag 协议与 `c1f2` SINF 重个性化研究参考 [khanhduytran0/3uFPSync](https://github.com/khanhduytran0/3uFPSync) 并以原生 Go/Swift 重新实现。第三方许可及声明见 [Licenses](UnfairPlayDesk/Licenses/) 和各 Vendor 目录。
