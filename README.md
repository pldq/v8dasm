# v8dasm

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

## GitHub Actions

- 推送到非 `main` 分支时，根据当前分支名（即 V8 版本号）构建各平台产物并上传
  artifact。artifact 中直接包含 `d8`、`v8dasm` 等文件，不再嵌套一层压缩包。
- 手动触发（`workflow_dispatch`）且不在 `main` 分支时，构建完成后还会创建或
  更新 GitHub Release，tag 为 `v<分支名>`，并上传所有平台产物。
- `main` 分支上的推送和手动触发都会被跳过。
