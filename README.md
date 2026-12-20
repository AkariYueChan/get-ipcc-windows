# Windows 一键 AEA 固件提取与 IPCC 打包脚本

双击 `执行这个.bat`，即可在 **Windows 10 / 11** 上直接从 iPhone 的 `.ipsw` 固件中提取运营商配置。脚本会自动将 `blacktop/ipsw` 克隆到本地并编译为原生 `ipsw.exe` 来解锁 `.dmg.aea` 镜像，再用 7-Zip 定向提取 `Carrier Bundles/iPhone` 到桌面的 `ipsw\Output\`，无需 macOS 或虚拟机。

## 运行前准备

- 支持 **Windows 10（1809+）及 Windows 11**（64 位 `x64` 或 `ARM64`），使用系统自带的 PowerShell 5.1（或已安装的 PowerShell 7）驱动。
- 请**自行配置好网络代理**或在稳定网络下运行，确保能访问 GitHub、Go 模块源（`proxy.golang.org`，国内网络也可提前配置环境变量 `GOPROXY=https://goproxy.cn,direct`）以及 Apple 密钥服务。脚本会自动继承终端 `HTTP_PROXY`/`HTTPS_PROXY` 或 Windows 系统代理。
- 请根据目标 iPhone 型号和所需系统版本下载 `.ipsw` 固件（可从 [IPSW.dev](https://ipsw.dev/) 或 [IPSW Downloads](https://ipsw.me/) 下载）。
- 将固件放入工作目录前，请确保桌面所在磁盘保留**至少相当于 IPSW 文件大小 3 倍的剩余空间**（例如 12 GB 固件建议预留 36 GB 以上）。
- 首次运行会自动拉取并本地编译 `blacktop/ipsw`，以及解压固件和解密大型镜像，耗时视网络与磁盘读写速度而定。

## 源码与依赖（全自动就绪）

`执行这个.bat` 首次运行时会将上游仓库 [blacktop/ipsw](https://github.com/blacktop/ipsw) `git clone` 到桌面的 `ipsw\` 目录（若未安装 Git，会优先尝试 `winget` 安装或回退到 Windows 内置的 `curl.exe` + `tar.exe` 获取源码）。

| 依赖 | 用途 |
| --- | --- |
| Git（或系统内置 `curl` + `tar`） | 将 `blacktop/ipsw` 克隆至桌面 `ipsw\` 目录。 |
| Go 工具链 + Zig（或 MinGW GCC） | 从本地克隆的 `blacktop/ipsw` 源码编译支持 LZFSE (CGO) 的 `build\ipsw.exe`。若本机未安装，脚本会自动下载官方便携版并校验 SHA-256，存入 `ipsw\.toolchain\`（无需管理员权限）。 |
| `build\ipsw.exe`（来自 `blacktop/ipsw`） | 替代 macOS 的 `aeota` + `/usr/bin/aea`：执行 `ipsw fw aea --key` 获取 FCS 密钥，并执行 `ipsw fw aea --key-val` 解密 `.dmg.aea` 为标准 `.dmg`。 |
| 7-Zip 22.00+（`7z.exe`） | 替代 macOS 的 `hdiutil` + `ditto`：解压 `.ipsw`、直接解析解密后的 `.dmg` 与内部 APFS 分区，定向导出 `System\Library\Carrier Bundles\iPhone`。若未安装，脚本会自动获取官方 7-Zip 便携组件。 |

## 使用步骤

1. 双击 `执行这个.bat`。
2. 看到终端提示后，将下载好的 `.ipsw` 固件放入桌面 `ipsw\Downloads\` 目录，回到终端输入 `y` 并回车。
3. 等待脚本解压固件、自动选中大于 7 GB 的系统 `.dmg.aea` 镜像、编译本地 `ipsw.exe` 并获取解密密钥。若网络超时，可按提示检查代理后输入 `y` 重试，或直接粘贴代理地址（如 `http://127.0.0.1:7890`）回车重试。
4. 解密与提取完成后，脚本会自动在 Windows 资源管理器中打开导出目录 `桌面\ipsw\Output\YYYY-MM-DD-NNN\`（每日编号从 `001` 递增）。
5. 终端会询问是否去掉 `.bundle` 后缀：由于 Windows 资源管理器原生即可双击打开 `.bundle` 文件夹（不像 macOS Finder 会将其视为包），直接输入 `n` 保留原名即可；若输入 `y` 也会与 macOS 版一致地去掉后缀并同步更新目录联接。

导出目录中的文本 `.plist` 与 `.pri` 文件可直接用 VS Code 打开；二进制 `.plist` 可用 `桌面\ipsw\build\ipsw.exe plist <文件路径>` 查看。

---

# 一键打包 IPCC

在 Windows 上双击 `一键打包ipcc.bat`，可以把运营商配置目录打包为桌面上的 `Output.ipcc`。该脚本仅使用 Windows 内置的 `.NET ZipArchive` 组件，**零外部依赖，可完全独立运行**。

## 打包步骤

1. 双击 `一键打包ipcc.bat`。脚本会在桌面创建并自动打开 `Payload` 文件夹。
2. 从导出的运营商配置中选择**目标运营商的实际文件夹**（如 `CTM_mo.bundle` 或去掉后缀的 `CTM_mo`，请勿拖入 `46000` 这类数字编号目录联接），拖入桌面的 `Payload` 文件夹。
3. 等复制完成后，在终端输入 `y` 并回车。
4. 脚本会将 `Payload` 内的目录整理为普通文件夹保留在桌面，同时在压缩包内部严格按 iOS 规范写入正斜杠（`/`）路径 `Payload/<运营商>.bundle/...` 与标准 Unix 权限位（目录 `0755`、文件 `0644`），自动剔除 `Thumbs.db`、`desktop.ini`、`.DS_Store` 等系统杂项文件，通过 ZIP 完整性校验后保存为桌面的 `Output.ipcc`。

## 刷入 IPCC

- **爱思助手（Windows 版）**：数据线连接 iPhone → **工具箱 → 更新 IPCC 文件** → 选择桌面的 `Output.ipcc` → 立即更新。
- **iTunes（Windows 版）**：先在命令提示符执行 `"%ProgramFiles%\iTunes\iTunes.exe" /setPrefInt carrier-testing 1` 开启运营商测试模式，打开 iTunes 连接手机，按住 `Shift` 点击**检查更新**，右下角文件类型切换为 **iPhone/iPad 运营商配置文件 (`*.ipcc`)**，选中 `Output.ipcc` 刷入。
