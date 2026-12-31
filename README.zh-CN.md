# v8dasm

[English](README.md) | 简体中文

`v8dasm` 是一个用于反汇编 V8 字节码缓存文件的命令行工具。它基于
[noelex/v8dasm](https://github.com/noelex/v8dasm) 的思路实现，并适配当前
V8 子模块的版本。

输入文件是 V8 code cache（例如 `vm.Script` 的 `cachedData` 或 bytenode
生成的 `.jsc` 文件）。`v8dasm` 通过 V8 的 `ScriptCompiler` 消费该缓存，
由打过补丁的 V8 在反序列化时把每个函数的字节码反汇编输出到标准输出。

## 文件说明

- `v8dasm/v8dasm.cc`：命令行程序源码。
- `patches/v8dasm.patch`：对 V8 源码的补丁：
  - 在 `CodeSerializer::Deserialize` 反序列化成功后输出顶层函数的反汇编；
  - 在 `SharedFunctionInfoPrint` 输出嵌套函数的反汇编；
  - 在 `HeapObjectShortPrint` 中展开打印 `SharedFunctionInfo`、`FixedArray`
    和 `ObjectBoilerplateDescription` 的内容；
  - 在 V8 的 `BUILD.gn` 中增加 `v8dasm` 可执行文件目标。
- `.github/scripts/build-v8.sh` / `.github/scripts/build-v8.ps1`：构建脚本，
  会同步 V8 依赖、应用补丁、编译 `d8` 和 `v8dasm`，并打包产物。构建使用
  `sccache` 缓存编译结果，并关闭调试符号以缩短编译时间。

## 使用方法

```console
$ v8dasm <bytecode-cache-file>
$ v8dasm - < bytecode-cache-file
```

反汇编结果写入标准输出，错误信息写入标准错误。使用 `-` 可以从标准输入读取
缓存文件。

如果 V8 是以 external startup data 方式构建的，`v8dasm` 需要与
`icudtl.dat`、`snapshot_blob.bin` 放在同一目录；构建产物包中已经包含它们。

缓存头部中的 magic number 和 read-only snapshot checksum 不会被改写，因此
输入缓存应该由相同 V8 版本和兼容的构建配置生成；版本、源码和 flags 哈希会
由 `v8dasm` 生成参考缓存后覆盖，所以不需要与输入缓存的源码文本或启动 flags
完全一致。

关于 `snapshot_blob.bin`：

- 它不是编译 `v8dasm` 的输入文件；构建 V8 时会由 `mksnapshot` 自行生成。
- 它是运行时加载的启动快照。V8 以 external startup data 方式构建时，
  `v8dasm` / `d8` 必须从可执行文件同目录读取 `snapshot_blob.bin`。
- 所有变体在打包时都会带上 V8 构建生成的 `snapshot_blob.bin`。对于 Electron
  变体，这个文件只保证二进制自身能运行；要反汇编 Electron 应用生成的 `.jsc`，
  需要从对应的 Electron 应用中取出 `v8_context_snapshot.bin`，复制到
  `v8dasm.exe` 同目录并改名为 `snapshot_blob.bin`，覆盖构建生成的文件。

## 构建

在 Linux/macOS 上：

```bash
V8_VERSION="$(git branch --show-current)"
TARGET_CPU=x64 BUILD_NAME=linux-x64 V8_VERSION="${V8_VERSION}" \
  bash .github/scripts/build-v8.sh
```

在 Windows PowerShell 上：

```powershell
$env:TARGET_CPU = 'x64'
$env:BUILD_NAME = 'windows-x64'
$env:V8_VERSION = (git branch --show-current)
./.github/scripts/build-v8.ps1
```

构建产物位于 `dist/`，压缩包内同时包含 `d8` 和 `v8dasm`。

### Electron 兼容构建

除普通构建外，还提供 `windows-x64-electron` 和 `windows-x86-electron` 变体，
用于反汇编 Electron 生成的 x64 / x86 `.jsc` 文件。这些变体使用与 Electron
一致的 V8 构建配置（official 构建、Electron embedder string、promise 相关
编译参数等）。

这些变体在构建时仍会生成自己的 `snapshot_blob.bin`，但它不一定与目标
Electron 应用生成 `.jsc` 时使用的快照一致。要反汇编 Electron 生成的
`.jsc`，请从生成该文件的 Electron 应用目录中取出 `v8_context_snapshot.bin`，
复制到 `v8dasm.exe` 同目录并重命名为 `snapshot_blob.bin`，覆盖构建生成的
文件。该 snapshot 必须来自相同 V8 版本和构建配置的 Electron，否则 code
cache 的 read-only snapshot 校验会失败。

不同 Electron 版本可能使用不同的 V8 版本或构建参数；切换到其他 V8 分支时，
需要确认并同步调整构建脚本中的 Electron 相关 GN 参数。

本地运行该变体时，可以设置：

```bash
BUILD_VARIANT=electron \
TARGET_CPU=x64 BUILD_NAME=windows-x64-electron V8_VERSION="$(git branch --show-current)" \
  bash .github/scripts/build-v8.sh
```

## GitHub Actions

- 推送到非 `main` 分支时，根据当前分支名（即 V8 版本号）构建各平台产物并上传
  artifact。artifact 中直接包含 `d8`、`v8dasm` 等文件，不再嵌套一层压缩包。
  Windows 额外构建 `windows-x64-electron` 和 `windows-x86-electron` 变体，
  供 Electron 生成的 `.jsc` 使用。
- 手动触发（`workflow_dispatch`）且不在 `main` 分支时，构建完成后还会创建或
  更新 GitHub Release，tag 为 `v<分支名>`，并上传所有平台产物。
- `main` 分支上的推送和手动触发都会被跳过。
