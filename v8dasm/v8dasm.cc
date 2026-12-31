// v8dasm: disassemble V8 bytecode stored in a V8 code cache file.
//
// The tool feeds the code cache to V8's ScriptCompiler in "consume code cache"
// mode. The V8 sources are patched (see patches/v8dasm.patch) so
// that CodeSerializer::Deserialize prints the disassembly of every deserialized
// bytecode array to stdout.

#include <cstdint>
#include <cstring>
#include <fstream>
#include <iostream>
#include <iterator>
#include <limits>
#include <memory>
#include <string>
#include <vector>

#include <libplatform/libplatform.h>
#include <v8.h>

namespace {

// Source text used to produce a valid code cache header. The real source text
// is not needed: only the header hashes are taken from it.
constexpr char kDummySource[] = "\"v8dasm\"";

// Layout of the V8 code cache header (src/snapshot/code-serializer.h):
//   0: magic number
//   4: version hash
//   8: source hash
//  12: flags hash
//  16: read-only snapshot checksum
//  20: payload length
//  24: checksum
// The magic number and the read-only snapshot checksum depend on the V8 build
// and must match ours. Version, source and flags hashes are replaced with the
// ones from the dummy code cache so any cache produced by the same V8 version
// can be fed to the deserializer (same approach as noelex/v8dasm).
constexpr size_t kHeaderSkipMagic = sizeof(uint32_t);
constexpr size_t kHeaderCopiedFieldsEnd = 4 * sizeof(uint32_t);

bool ReadAllBytes(const std::string& path, std::vector<uint8_t>* buffer,
                  std::string* error) {
  if (path == "-") {
    buffer->assign(std::istreambuf_iterator<char>(std::cin),
                   std::istreambuf_iterator<char>());
    if (buffer->empty()) {
      *error = "no input was read from stdin";
      return false;
    }
    if (buffer->size() > static_cast<size_t>(std::numeric_limits<int>::max())) {
      *error = "input is too large";
      return false;
    }
    return true;
  }

  std::ifstream file(path, std::ios::binary | std::ios::ate);
  if (!file) {
    *error = "cannot open file: " + path;
    return false;
  }
  const std::streamoff size = file.tellg();
  if (size <= 0) {
    *error = "file is empty or unreadable: " + path;
    return false;
  }
  if (size > std::numeric_limits<int>::max()) {
    *error = "file is too large: " + path;
    return false;
  }
  file.seekg(0, std::ios::beg);
  buffer->resize(static_cast<size_t>(size));
  if (!file.read(reinterpret_cast<char*>(buffer->data()), size)) {
    *error = "failed to read file: " + path;
    return false;
  }
  return true;
}

std::unique_ptr<v8::ScriptCompiler::CachedData> CreateDummyCodeCache(
    v8::Isolate* isolate) {
  v8::HandleScope handle_scope(isolate);
  v8::Local<v8::Context> context = isolate->GetCurrentContext();

  v8::Local<v8::String> source;
  if (!v8::String::NewFromUtf8(isolate, kDummySource).ToLocal(&source)) {
    return nullptr;
  }

  v8::Local<v8::Script> script;
  if (!v8::Script::Compile(context, source).ToLocal(&script)) {
    return nullptr;
  }

  v8::Local<v8::UnboundScript> unbound = script->GetUnboundScript();
  if (unbound.IsEmpty()) {
    return nullptr;
  }

  return std::unique_ptr<v8::ScriptCompiler::CachedData>(
      v8::ScriptCompiler::CreateCodeCache(unbound));
}

bool DisassembleCodeCache(v8::Isolate* isolate, std::vector<uint8_t>* data,
                          std::string* error) {
  if (data->size() < kHeaderCopiedFieldsEnd) {
    *error = "input is too small to be a V8 code cache";
    return false;
  }

  std::unique_ptr<v8::ScriptCompiler::CachedData> dummy =
      CreateDummyCodeCache(isolate);
  if (!dummy) {
    *error = "failed to create a reference code cache";
    return false;
  }
  if (dummy->length < static_cast<int>(kHeaderCopiedFieldsEnd)) {
    *error = "reference code cache is too small";
    return false;
  }

  // Copy version hash, source hash and flags hash from the reference cache.
  std::memcpy(data->data() + kHeaderSkipMagic,
              dummy->data + kHeaderSkipMagic,
              kHeaderCopiedFieldsEnd - kHeaderSkipMagic);

  v8::HandleScope handle_scope(isolate);

  v8::Local<v8::Context> context = isolate->GetCurrentContext();
  v8::Context::Scope context_scope(context);

  v8::Local<v8::String> source;
  if (!v8::String::NewFromUtf8(isolate, kDummySource).ToLocal(&source)) {
    *error = "failed to allocate source string";
    return false;
  }
  v8::Local<v8::Value> resource_name;
  if (!v8::String::NewFromUtf8(isolate, "code.jsc").ToLocal(&resource_name)) {
    *error = "failed to allocate resource name";
    return false;
  }
  v8::ScriptOrigin origin(resource_name);

  // Source takes ownership of the CachedData object, but not of the buffer.
  auto* cached_data = new v8::ScriptCompiler::CachedData(
      data->data(), static_cast<int>(data->size()),
      v8::ScriptCompiler::CachedData::BufferNotOwned);
  v8::ScriptCompiler::Source source_with_cache(source, origin, cached_data);

  v8::TryCatch try_catch(isolate);
  v8::Local<v8::UnboundScript> unbound;
  const bool compiled = v8::ScriptCompiler::CompileUnboundScript(
                            isolate, &source_with_cache,
                            v8::ScriptCompiler::kConsumeCodeCache)
                            .ToLocal(&unbound);
  if (!compiled) {
    *error = "failed to compile code cache";
    if (try_catch.HasCaught()) {
      v8::String::Utf8Value exception(isolate, try_catch.Exception());
      if (*exception != nullptr) {
        *error += ": ";
        *error += *exception;
      }
    }
    return false;
  }

  // V8 falls back to compiling the dummy source when a code cache is rejected
  // (for example because it was built by an incompatible V8 configuration).
  if (cached_data->rejected) {
    *error = "V8 rejected the code cache (incompatible V8 version or build configuration)";
    return false;
  }

  return true;
}

void PrintUsage(const char* argv0) {
  std::cerr << "Usage: " << argv0 << " <bytecode-cache-file>\n"
            << "Disassembles a V8 code cache file to stdout.\n"
            << "Use '-' to read the code cache from stdin.\n";
}

// Mirrors v8::base::RelativePath: look for snapshot_blob.bin next to the
// executable (or in the current directory when argv[0] has no path).
std::string SnapshotBlobPath(const char* argv0) {
  std::string path = argv0 != nullptr ? argv0 : "";
  size_t basename_start = path.size();
  while (basename_start > 0 && path[basename_start - 1] != '/' &&
         path[basename_start - 1] != '\\') {
    --basename_start;
  }
  path.resize(basename_start);
  path += "snapshot_blob.bin";
  return path;
}

}  // namespace

int main(int argc, char* argv[]) {
  if (argc != 2 || std::strcmp(argv[1], "-h") == 0 ||
      std::strcmp(argv[1], "--help") == 0) {
    PrintUsage(argc > 0 ? argv[0] : "v8dasm");
    return argc == 2 ? 0 : 1;
  }

  std::vector<uint8_t> data;
  std::string error;
  if (!ReadAllBytes(argv[1], &data, &error)) {
    std::cerr << "v8dasm: " << error << "\n";
    return 1;
  }

  // Same flags as the reference implementation. The flags hash in the code
  // cache header is replaced by the one from the reference cache, so these
  // flags do not have to match the flags used to create the input cache.
  // v8dasm_create_context_from_scratch makes V8 use the snapshot's read-only
  // and startup data while bootstrapping a fresh context, so snapshots with
  // embedder-specific contexts (such as Electron's v8_context_snapshot.bin)
  // can be loaded. The read-only snapshot checksum still comes from the blob.
  v8::V8::SetFlagsFromString(
      "--no-lazy --no-flush-bytecode --v8dasm-create-context-from-scratch");

  // Load icudtl.dat from next to the executable.
  if (!v8::V8::InitializeICUDefaultLocation(argv[0])) {
    std::cerr << "v8dasm: warning: failed to initialize ICU\n";
  }

  std::unique_ptr<v8::Platform> platform = v8::platform::NewDefaultPlatform();
  v8::V8::InitializePlatform(platform.get());
  if (!v8::V8::Initialize()) {
    std::cerr << "v8dasm: failed to initialize V8\n";
    return 1;
  }

  // Load snapshot_blob.bin next to the executable ourselves instead of through
  // InitializeExternalStartupData, because the blob is passed per isolate.
  std::vector<uint8_t> snapshot_bytes;
  const std::string snapshot_path =
      SnapshotBlobPath(argc > 0 ? argv[0] : nullptr);
  if (!ReadAllBytes(snapshot_path, &snapshot_bytes, &error)) {
    std::cerr << "v8dasm: " << error << "\n";
    return 1;
  }
  v8::StartupData snapshot_blob{
      reinterpret_cast<const char*>(snapshot_bytes.data()),
      static_cast<int>(snapshot_bytes.size())};

  int exit_code = 0;
  {
    v8::Isolate::CreateParams create_params;
    create_params.array_buffer_allocator =
        v8::ArrayBuffer::Allocator::NewDefaultAllocator();
    create_params.snapshot_blob = &snapshot_blob;
    v8::Isolate* isolate = v8::Isolate::New(create_params);
    {
      v8::Isolate::Scope isolate_scope(isolate);
      v8::HandleScope handle_scope(isolate);
      v8::Local<v8::Context> context = v8::Context::New(isolate);
      v8::Context::Scope context_scope(context);

      if (!DisassembleCodeCache(isolate, &data, &error)) {
        std::cerr << "v8dasm: " << error << "\n";
        exit_code = 1;
      } else {
        std::cout << std::flush;
      }
    }
    isolate->Dispose();
    delete create_params.array_buffer_allocator;
  }

  v8::V8::Dispose();
  v8::V8::DisposePlatform();
  return exit_code;
}
