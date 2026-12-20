# Windows 版从 IPSW 导出 iPhone 运营商配置技术文档

本文档说明 Windows 版脚本如何按照原 macOS 版脚本的架构原理，在 Windows 10/11 上通过本地克隆编译 `blacktop/ipsw` 替代 macOS 的 AEA 解锁流程，并结合 Windows 下的 7-Zip APFS 解析与 `.NET` 原生打包完成全链路导出。

## 1. 架构映射对比（macOS vs Windows）

| 阶段 | 原 macOS 版方案 | Windows 版实现方案 |
| --- | --- | --- |
| 入口与并发锁 | `.command` (`zsh`) + `/usr/bin/shlock` | `.bat` 引导 PowerShell + `[IO.File]::Open(..., FileShare::None)` 系统文件句柄锁 |
| 上游仓库准备 | `git clone dhinakg/aeota` 到 `~/Desktop/aeota` | `git clone --depth 1 blacktop/ipsw` 到 `桌面\ipsw`（缺失 Git 时支持 `winget` 或 `curl.exe` + `tar.exe` 回退） |
| 本地工具编译 | Xcode / `swiftc` / `clang++` 编译 `aastuff` + Python `venv` | Go (`GOTOOLCHAIN=auto`) + Zig C 编译器 (`CGO_ENABLED=1`) 本地编译 `.\cmd\ipsw` 为 `build\ipsw.exe` |
| 获取密钥与解锁 AEA | `get_key.py` + `/usr/bin/aea decrypt` | `build\ipsw.exe fw aea --key` 获取密钥 + `build\ipsw.exe fw aea --key-val` 纯 Go + `lzfse-cgo` 多线程解密 |
| 解压 DMG 导出配置 | `hdiutil attach` 挂载 + `ditto` 复制 | 7-Zip 22.00+ (`7z.exe`) 解析 DMG 及内嵌 `.apfs` 分区，定向提取 `Carrier Bundles\iPhone` 并用 NTFS Junction 还原符号链接 |
| 打包 `.ipcc` | `ditto` + `/usr/bin/zip -r -X` | `.NET System.IO.Compression.ZipArchive` 强制写入 POSIX 正斜杠 `/` 与 `0755`/`0644` Unix 权限属性 |

## 2. 准备仓库与固件

1. **桌面与代理探测**：通过 `[Environment]::GetFolderPath('Desktop')` 定位真实桌面（兼容 OneDrive 桌面重定向）。若终端未显式设置 `HTTP_PROXY`/`HTTPS_PROXY`，脚本自动读取 Windows 系统代理并注入会话环境变量。
2. **克隆 `blacktop/ipsw`**：在 `桌面\ipsw` 准备源码。已有 `.git` 时校验 `origin` 是否指向 `blacktop/ipsw` 并直接复用；否则浅克隆（`--depth 1`）至同盘临时目录校验完整后再原子移动至 `桌面\ipsw`。
3. **固件解压与断点恢复**：提示用户将 `.ipsw` 放入 `桌面\ipsw\Downloads`。将 `.ipsw` 改名为 `.zip` 并在 `.ipsw-pending` 记录标记文件；若中途退出，再次运行会自动接着解压未完成的 `.zip`。解压前校验所有同名文件 SHA-256，防止多固件混放产生静默覆盖。
4. **筛选主系统镜像**：递归搜索严格大于 `7,000,000,000` 字节的 `.dmg.aea` 文件。唯一匹配时自动选中，多个匹配时交互选择编号，并将绝对路径写入 `桌面\ipsw\image-path.txt`。

## 3. 本地编译 `blacktop/ipsw`

`blacktop/ipsw` 的 `pkg/aea` 包内置了完整的 AEA1 格式解析器与纯 Go 并发解密管线，其中分段解压依赖 `github.com/blacktop/lzfse-cgo`（C 语言实现的 LZFSE / LZVN / LZBITMAP 解码器），因此在 Windows 上编译需开启 `CGO_ENABLED=1`：

1. **Go 工具链**：检测本机 Go 1.21+ 并启用 `GOTOOLCHAIN=auto`（自动匹配 `ipsw/go.mod` 声明的 Go 版本）；若本机未安装 Go，自动从 `go.dev` 下载对应架构便携包、核对官方 SHA-256 后解包至 `桌面\ipsw\.toolchain\go`。
2. **CGO 编译器**：与 `blacktop/ipsw` 官方 `hack/goreleaser/windows.yml` 保持一致，优先使用 `zig cc -target x86_64-windows-gnu`（或 `aarch64-windows-gnu`），也兼容本机 64 位 MinGW `gcc`。若两者均缺失，自动从 `ziglang.org` 下载便携版 Zig 并核对 SHA-256。
3. **编译与缓存复用**：在仓库根目录依次执行 `go mod download` 与 `go build -trimpath -ldflags "-s -w" -o build\ipsw.exe .\cmd\ipsw`，并将当前 Git `HEAD` 提交哈希写入 `build\ipsw.stamp`。后续运行检测到提交未变且二进制可用时直接跳过编译。

## 4. 获取密钥并解锁 `.dmg.aea`

```powershell
& "$repo\build\ipsw.exe" fw aea --key "$image"
& "$repo\build\ipsw.exe" fw aea --key-val "base64:$key" --output "$stageDir" "$image"
```

- **取密钥**：`ipsw fw aea --key` 会优先检索仓库内置的 `pkg/aea/data/fcs-keys.gz` 离线密钥库；若为新发布固件，则自动向 AEA 头部 `com.apple.wkms.fcs-key-url` 发起请求并通过标准 HPKE（DHKEM P-256 + HKDF-SHA256 + AES-256-GCM）解封对称密钥。单次请求限时 30 秒，超时支持交互更新代理并重试。密钥保存在 `<镜像>.dmg.aea.key`。
- **解密与完整性校验**：`ipsw` 在非 macOS 平台上自动启用纯 Go AEA 解密实现，逐段校验 Root Header HMAC、Cluster HMAC、Segment SHA-256/Murmur 校验和以及尾部 Padding HMAC，核对最终明文大小与头部声明完全一致后，由脚本从临时目录原子移入 `<镜像名>.dmg`。重复运行时若同名 `.dmg` 已存在且通过 7-Zip 容器结构检查，则直接复用。

## 5. Windows 下提取 DMG / APFS 中的运营商配置

Windows 内核不原生支持挂载 APFS，脚本采用 **7-Zip 22.00+** 原生只读解析 DMG 与 APFS：

1. 执行 `7z.exe l -slt -sccUTF-8` 读取 DMG 内部条目清单。
2. **兼容双层分区结构**：若 DMG 顶层直接暴露文件系统树，则直接定位 `System\Library(或 Libraries)\Carrier Bundles\iPhone`；若 DMG 顶层为 GPT 分区表（暴露 `0.apfs` / `Apple_APFS` 等分区文件），则先单独提取内部 APFS 分区文件至临时目录，再对该 APFS 镜像定向提取 `Carrier Bundles\iPhone`，提取完毕立即清理临时分区文件。
3. **无管理员权限下的符号链接还原**：iOS 运营商目录包含大量 MCC/MNC 数字软链接（如 `46000 -> CMCC_cn.bundle`）。Windows 普通用户默认缺少创建 POSIX 符号链接的 `SeCreateSymbolicLinkPrivilege` 特权。脚本根据 `7z l -slt` 清单逐一核对全部实文件字节长度，并将目录软链接自动转换为**无需管理员权限**的 NTFS 目录联接（Directory Junction，`mklink /J`），文件软链接则复制目标文件落地，确保导出结果完整可用。
4. 导出目录按 `桌面\ipsw\Output\YYYY-MM-DD-NNN` 递增命名，并在资源管理器自动打开。

## 6. 独立打包 `.ipcc` 的跨平台规范保障

iOS 设备上的 `CommCenter` / 安装服务要求 `.ipcc`（本质为 ZIP）内部路径必须使用正斜杠 `/`（如 `Payload/CTM_mo.bundle/carrier.plist`）。`scripts\pack-ipcc.ps1` 直接调用 `.NET System.IO.Compression.ZipArchive`：

- 拒绝将文件、快捷方式或顶层目录联接误打包进 `Payload`；
- 显式写入以 `/` 结尾的目录条目及正斜杠文件路径，并在 `ExternalAttributes` 中注入标准 Unix 权限位（目录 `040755`、文件 `0100644`）；
- 过滤 `Thumbs.db`、`desktop.ini`、`.DS_Store`、`__MACOSX`、`._*`；
- 落盘前重新以只读流完整解压校验全部条目 CRC32 与路径斜杠格式，通过后生成 `桌面\Output.ipcc`。
