#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <hilog/log.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#include "napi/native_api.h"

namespace {

constexpr unsigned int kLogDomain = 0xFF12;
constexpr char kLogTag[] = "FlClashBridge";
constexpr uint32_t kMaxMessage = 256 * 1024;
constexpr int kProtectTimeoutSeconds = 5;

void Log(const std::string &message) {
  OH_LOG_Print(LOG_APP, LOG_INFO, kLogDomain, kLogTag, "%{public}s",
               message.c_str());
}

void LogError(const std::string &message) {
  OH_LOG_Print(LOG_APP, LOG_ERROR, kLogDomain, kLogTag, "%{public}s",
               message.c_str());
}

std::string g_last_error;
std::mutex g_error_mutex;

void ClearError() {
  std::lock_guard<std::mutex> lock(g_error_mutex);
  g_last_error.clear();
}

void SetError(const std::string &message) {
  std::lock_guard<std::mutex> lock(g_error_mutex);
  g_last_error = message;
  LogError(message);
}

std::string GetError() {
  std::lock_guard<std::mutex> lock(g_error_mutex);
  return g_last_error;
}

bool JsonFindKey(const std::string &json, const std::string &key,
                 size_t *value_pos) {
  const std::string needle = "\"" + key + "\"";
  const size_t key_pos = json.find(needle);
  if (key_pos == std::string::npos) {
    return false;
  }
  const size_t colon = json.find(':', key_pos + needle.size());
  if (colon == std::string::npos) {
    return false;
  }
  size_t pos = colon + 1;
  while (pos < json.size() && (json[pos] == ' ' || json[pos] == '\t')) {
    ++pos;
  }
  *value_pos = pos;
  return pos < json.size();
}

bool JsonInt(const std::string &json, const std::string &key, int64_t *out) {
  size_t pos = 0;
  if (!JsonFindKey(json, key, &pos)) {
    return false;
  }
  char *end = nullptr;
  const long long value = std::strtoll(json.c_str() + pos, &end, 10);
  if (end == json.c_str() + pos) {
    return false;
  }
  *out = value;
  return true;
}

bool JsonBool(const std::string &json, const std::string &key, bool *out) {
  size_t pos = 0;
  if (!JsonFindKey(json, key, &pos)) {
    return false;
  }
  if (json.compare(pos, 4, "true") == 0) {
    *out = true;
    return true;
  }
  if (json.compare(pos, 5, "false") == 0) {
    *out = false;
    return true;
  }
  return false;
}

std::string JsonEscape(const std::string &value) {
  std::string out;
  out.reserve(value.size() + 8);
  for (const char c : value) {
    switch (c) {
      case '"':
        out += "\\\"";
        break;
      case '\\':
        out += "\\\\";
        break;
      case '\n':
        out += "\\n";
        break;
      case '\r':
        out += "\\r";
        break;
      case '\t':
        out += "\\t";
        break;
      default:
        out.push_back(c);
        break;
    }
  }
  return out;
}

// ---------------------------------------------------------------- core ABI

using ConcordStartFn = int (*)(void (*)(void *), void *);
using ConcordProtectFn = bool (*)(void *, int);
using ConcordResolveUidFn = int (*)(void *, int, const char *, const char *);
using ConcordResolvePackageFn = size_t (*)(void *, int, uint8_t *, size_t);
using ConcordReleaseFn = void (*)(void *);

struct ConcordPlatformHost {
  void *context;
  ConcordProtectFn protect;
  ConcordResolveUidFn resolve_uid;
  ConcordResolvePackageFn resolve_package;
  ConcordReleaseFn release;
};

using ConcordSetHostFn = int (*)(const ConcordPlatformHost *);
using ConcordDeliverFn = bool (*)(void *, const uint8_t *, size_t);
using ConcordOpenCallbackFn = uint64_t (*)(ConcordDeliverFn, void *, void (*)(void *));
using ConcordSendFn = int (*)(uint64_t, const uint8_t *, size_t);
using ConcordCloseFn = void (*)(uint64_t);
using ConcordAdoptFdFn = uint64_t (*)(int);

struct CoreApi {
  void *handle = nullptr;
  ConcordStartFn start = nullptr;
  ConcordSetHostFn set_host = nullptr;
  ConcordOpenCallbackFn open_callback = nullptr;
  ConcordSendFn send = nullptr;
  ConcordCloseFn close = nullptr;
  ConcordAdoptFdFn adopt_fd = nullptr;
  std::string library_dir;
};

CoreApi g_core;
std::mutex g_core_mutex;

template <typename T>
bool ResolveSymbol(void *handle, const char *name, T *out) {
  void *symbol = dlsym(handle, name);
  if (symbol == nullptr) {
    SetError(std::string("missing core symbol: ") + name);
    return false;
  }
  *out = reinterpret_cast<T>(symbol);
  return true;
}

std::string DirName(const std::string &path) {
  const size_t slash = path.find_last_of('/');
  if (slash == std::string::npos) {
    return ".";
  }
  if (slash == 0) {
    return "/";
  }
  return path.substr(0, slash);
}

bool EnsureCoreLoadedLocked() {
  if (g_core.handle != nullptr) {
    return true;
  }
  Dl_info info{};
  std::string library_dir;
  if (dladdr(reinterpret_cast<void *>(&EnsureCoreLoadedLocked), &info) != 0 &&
      info.dli_fname != nullptr) {
    library_dir = DirName(info.dli_fname);
  }
  std::vector<std::string> candidates;
  if (!library_dir.empty()) {
    candidates.push_back(library_dir + "/libconcord.so");
  }
  candidates.push_back("libconcord.so");
  void *handle = nullptr;
  std::string last_error;
  for (const auto &candidate : candidates) {
    handle = dlopen(candidate.c_str(), RTLD_NOW | RTLD_GLOBAL);
    if (handle != nullptr) {
      break;
    }
    const char *reason = dlerror();
    last_error = reason != nullptr ? reason : "dlopen failed";
  }
  if (handle == nullptr) {
    SetError("unable to load libconcord.so: " + last_error);
    return false;
  }
  CoreApi api;
  api.handle = handle;
  if (!ResolveSymbol(handle, "concord_start", &api.start) ||
      !ResolveSymbol(handle, "concord_set_platform_host", &api.set_host) ||
      !ResolveSymbol(handle, "concord_open_callback", &api.open_callback) ||
      !ResolveSymbol(handle, "concord_send", &api.send) ||
      !ResolveSymbol(handle, "concord_close", &api.close) ||
      !ResolveSymbol(handle, "concord_adopt_fd", &api.adopt_fd)) {
    dlclose(handle);
    return false;
  }
  api.library_dir = library_dir;
  if (!library_dir.empty()) {
    const std::string tsnet = library_dir + "/libconcord_tsnet.so";
    if (access(tsnet.c_str(), R_OK) == 0) {
      setenv("CONCORD_TSNET_LIB", tsnet.c_str(), 1);
    }
  }
  const int started = api.start(nullptr, nullptr);
  if (started != 0) {
    SetError("concord_start failed: " + std::to_string(started));
    dlclose(handle);
    return false;
  }
  g_core = api;
  return true;
}

bool EnsureCoreLoaded() {
  std::lock_guard<std::mutex> lock(g_core_mutex);
  return EnsureCoreLoadedLocked();
}

// ------------------------------------------------------- Unix socket framing

bool SendMessage(int fd, const std::string &payload, int pass_fd) {
  if (fd < 0) {
    return false;
  }
  uint8_t header[4] = {
      static_cast<uint8_t>((payload.size() >> 24) & 0xFF),
      static_cast<uint8_t>((payload.size() >> 16) & 0xFF),
      static_cast<uint8_t>((payload.size() >> 8) & 0xFF),
      static_cast<uint8_t>(payload.size() & 0xFF),
  };
  struct iovec iov[2];
  iov[0].iov_base = header;
  iov[0].iov_len = sizeof(header);
  iov[1].iov_base = const_cast<char *>(payload.data());
  iov[1].iov_len = payload.size();
  struct msghdr message{};
  message.msg_iov = iov;
  message.msg_iovlen = 2;
  char control[CMSG_SPACE(sizeof(int))];
  if (pass_fd >= 0) {
    std::memset(control, 0, sizeof(control));
    message.msg_control = control;
    message.msg_controllen = sizeof(control);
    struct cmsghdr *cmsg = CMSG_FIRSTHDR(&message);
    cmsg->cmsg_level = SOL_SOCKET;
    cmsg->cmsg_type = SCM_RIGHTS;
    cmsg->cmsg_len = CMSG_LEN(sizeof(int));
    std::memcpy(CMSG_DATA(cmsg), &pass_fd, sizeof(int));
  }
  const size_t expected = sizeof(header) + payload.size();
  size_t sent = 0;
  while (sent < expected) {
    ssize_t n;
    if (sent == 0) {
      do {
        n = sendmsg(fd, &message, MSG_NOSIGNAL);
      } while (n < 0 && errno == EINTR);
    } else {
      // A partial write after the first chunk carries no more descriptors.
      iov[0].iov_base = header + sent;
      iov[0].iov_len = sent < sizeof(header) ? sizeof(header) - sent : 0;
      const size_t payload_sent =
          sent > sizeof(header) ? sent - sizeof(header) : 0;
      iov[1].iov_base = const_cast<char *>(payload.data()) + payload_sent;
      iov[1].iov_len = payload.size() - payload_sent;
      message.msg_control = nullptr;
      message.msg_controllen = 0;
      do {
        n = sendmsg(fd, &message, MSG_NOSIGNAL);
      } while (n < 0 && errno == EINTR);
    }
    if (n <= 0) {
      return false;
    }
    sent += static_cast<size_t>(n);
  }
  return true;
}

bool ReadMessage(int fd, std::string *payload, int *received_fd) {
  *received_fd = -1;
  uint8_t header[4];
  struct iovec iov;
  iov.iov_base = header;
  iov.iov_len = sizeof(header);
  char control[CMSG_SPACE(sizeof(int))];
  struct msghdr message{};
  message.msg_iov = &iov;
  message.msg_iovlen = 1;
  message.msg_control = control;
  message.msg_controllen = sizeof(control);
  ssize_t n;
  do {
    n = recvmsg(fd, &message, MSG_WAITALL);
  } while (n < 0 && errno == EINTR);
  if (n != static_cast<ssize_t>(sizeof(header))) {
    return false;
  }
  for (struct cmsghdr *cmsg = CMSG_FIRSTHDR(&message); cmsg != nullptr;
       cmsg = CMSG_NXTHDR(&message, cmsg)) {
    if (cmsg->cmsg_level == SOL_SOCKET && cmsg->cmsg_type == SCM_RIGHTS &&
        cmsg->cmsg_len >= CMSG_LEN(sizeof(int))) {
      int fd_value = -1;
      std::memcpy(&fd_value, CMSG_DATA(cmsg), sizeof(int));
      if (*received_fd < 0) {
        *received_fd = fd_value;
      } else {
        close(fd_value);
      }
    }
  }
  const uint32_t length = (static_cast<uint32_t>(header[0]) << 24) |
                          (static_cast<uint32_t>(header[1]) << 16) |
                          (static_cast<uint32_t>(header[2]) << 8) |
                          static_cast<uint32_t>(header[3]);
  if (length > kMaxMessage) {
    if (*received_fd >= 0) {
      close(*received_fd);
      *received_fd = -1;
    }
    return false;
  }
  payload->resize(length);
  size_t offset = 0;
  while (offset < length) {
    const ssize_t read = recv(fd, &(*payload)[offset], length - offset, 0);
    if (read < 0 && errno == EINTR) {
      continue;
    }
    if (read <= 0) {
      if (*received_fd >= 0) {
        close(*received_fd);
        *received_fd = -1;
      }
      return false;
    }
    offset += static_cast<size_t>(read);
  }
  return true;
}

// ---------------------------------------------------------- service session

struct ServiceSession {
  std::mutex mutex;
  std::condition_variable condition;
  std::deque<std::string> frames;
  bool alive = true;
  uint64_t handle = 0;
};

struct SessionContext {
  std::shared_ptr<ServiceSession> session;
};

bool DeliverSessionFrame(void *context, const uint8_t *data, size_t length) {
  auto *session_context = static_cast<SessionContext *>(context);
  auto session = session_context->session;
  std::lock_guard<std::mutex> lock(session->mutex);
  if (!session->alive) {
    return false;
  }
  session->frames.emplace_back(reinterpret_cast<const char *>(data), length);
  session->condition.notify_all();
  return true;
}

void ReleaseSessionContext(void *context) {
  delete static_cast<SessionContext *>(context);
}

std::shared_ptr<ServiceSession> g_service_session;
std::mutex g_service_mutex;

std::shared_ptr<ServiceSession> CurrentServiceSession(uint64_t handle) {
  std::lock_guard<std::mutex> lock(g_service_mutex);
  if (g_service_session == nullptr || g_service_session->handle != handle) {
    return nullptr;
  }
  return g_service_session;
}

// ---------------------------------------------------------- VPN host (app)

struct HostEvent {
  std::string json;
  int fd = -1;
};

struct VpnHost {
  std::mutex listen_mutex;
  int listen_fd = -1;
  std::string path;
  std::atomic<bool> running{false};
  std::thread accept_thread;

  std::mutex connection_mutex;
  int connection_fd = -1;

  std::mutex send_mutex;

  std::mutex protect_mutex;
  std::condition_variable protect_condition;
  int next_protect_id = 1;
  int pending_protect_id = 0;
  bool pending_protect_done = false;
  bool pending_protect_ok = false;

  std::mutex event_mutex;
  std::condition_variable event_condition;
  std::deque<HostEvent> events;
};

VpnHost g_host;

void FailPendingProtectLocked() {
  g_host.pending_protect_done = true;
  g_host.pending_protect_ok = false;
  g_host.protect_condition.notify_all();
}

void QueueHostEvent(const std::string &json, int fd) {
  std::lock_guard<std::mutex> lock(g_host.event_mutex);
  g_host.events.push_back(HostEvent{json, fd});
  g_host.event_condition.notify_all();
}

void ReadHostConnection(int fd) {
  while (true) {
    std::string payload;
    int received_fd = -1;
    if (!ReadMessage(fd, &payload, &received_fd)) {
      break;
    }
    const size_t type_pos = payload.find("\"type\"");
    if (type_pos == std::string::npos) {
      if (received_fd >= 0) {
        close(received_fd);
      }
      continue;
    }
    if (payload.find("\"protectResult\"") != std::string::npos) {
      int64_t id = 0;
      bool ok = false;
      JsonInt(payload, "id", &id);
      JsonBool(payload, "ok", &ok);
      {
        std::lock_guard<std::mutex> lock(g_host.protect_mutex);
        if (g_host.pending_protect_id == static_cast<int>(id)) {
          g_host.pending_protect_done = true;
          g_host.pending_protect_ok = ok;
          g_host.protect_condition.notify_all();
        }
      }
      if (received_fd >= 0) {
        close(received_fd);
      }
      continue;
    }
    if (payload.find("\"tun\"") != std::string::npos) {
      if (received_fd < 0) {
        QueueHostEvent("{\"type\":\"failed\",\"message\":\"tun fd missing\"}", -1);
      } else {
        QueueHostEvent("{\"type\":\"tun\",\"fd\":" + std::to_string(received_fd) + "}",
                       received_fd);
      }
      continue;
    }
    if (payload.find("\"status\"") != std::string::npos) {
      QueueHostEvent(payload, -1);
      if (received_fd >= 0) {
        close(received_fd);
      }
      continue;
    }
    if (received_fd >= 0) {
      close(received_fd);
    }
  }
}

void AcceptHostConnections() {
  while (g_host.running.load()) {
    const int fd = accept(g_host.listen_fd, nullptr, nullptr);
    if (fd < 0) {
      if (errno == EINTR) {
        continue;
      }
      if (!g_host.running.load()) {
        break;
      }
      std::this_thread::sleep_for(std::chrono::milliseconds(20));
      continue;
    }
    {
      std::lock_guard<std::mutex> lock(g_host.protect_mutex);
      g_host.connection_fd = fd;
      FailPendingProtectLocked();
    }
    ReadHostConnection(fd);
    {
      std::lock_guard<std::mutex> lock(g_host.protect_mutex);
      if (g_host.connection_fd == fd) {
        g_host.connection_fd = -1;
      }
      FailPendingProtectLocked();
    }
    close(fd);
    if (g_host.running.load()) {
      QueueHostEvent("{\"type\":\"lost\"}", -1);
    }
  }
}

bool HostProtect(void *, int fd) {
  // HarmonyOS keeps this app out of its own VPN routes (blockedApplications), so the core's sockets
  // already leave the tunnel. VpnConnection.protect on such a socket makes the system drop its
  // traffic (dials time out and accepted connections reset), so the call is not made.
  (void)fd;
  return true;
}

int HostResolveUid(void *, int, const char *, const char *) { return -1; }

size_t HostResolvePackage(void *, int, uint8_t *, size_t) { return 0; }

void HostRelease(void *) {}

ConcordPlatformHost g_platform_host{
    nullptr, HostProtect, HostResolveUid, HostResolvePackage, HostRelease};

bool StartHostLocked(const std::string &path) {
  if (g_host.running.load() && g_host.path == path) {
    return true;
  }
  if (g_host.running.load()) {
    return false;
  }
  if (path.empty() || path.size() >= sizeof(sockaddr_un::sun_path)) {
    SetError("invalid vpn socket path");
    return false;
  }
  const int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0) {
    SetError("vpn host socket failed: " + std::string(strerror(errno)));
    return false;
  }
  struct sockaddr_un address{};
  address.sun_family = AF_UNIX;
  std::strncpy(address.sun_path, path.c_str(), sizeof(address.sun_path) - 1);
  unlink(path.c_str());
  if (bind(fd, reinterpret_cast<struct sockaddr *>(&address), sizeof(address)) !=
      0) {
    SetError("vpn host bind failed: " + std::string(strerror(errno)));
    close(fd);
    return false;
  }
  chmod(path.c_str(), 0600);
  if (listen(fd, 1) != 0) {
    SetError("vpn host listen failed: " + std::string(strerror(errno)));
    close(fd);
    unlink(path.c_str());
    return false;
  }
  g_host.listen_fd = fd;
  g_host.path = path;
  g_host.running.store(true);
  g_host.accept_thread = std::thread(AcceptHostConnections);
  return true;
}

// ---------------------------------------------------- extension connection

struct ExtensionConnection {
  int fd = -1;
  std::atomic<bool> alive{true};
  std::mutex send_mutex;

  std::mutex protect_mutex;
  std::condition_variable protect_condition;
  struct ProtectRequest {
    int id = 0;
    int fd = -1;
  };
  std::deque<ProtectRequest> requests;
  std::map<int, int> request_fds;
  std::thread reader_thread;
};

std::mutex g_extension_mutex;
std::map<int, std::shared_ptr<ExtensionConnection>> g_extension_connections;
int g_next_extension_id = 1;

void ReadExtensionConnection(const std::shared_ptr<ExtensionConnection> &conn) {
  const int fd = conn->fd;
  while (true) {
    std::string payload;
    int received_fd = -1;
    if (!ReadMessage(fd, &payload, &received_fd)) {
      break;
    }
    if (payload.find("\"protect\"") != std::string::npos) {
      int64_t id = 0;
      JsonInt(payload, "id", &id);
      {
        std::lock_guard<std::mutex> lock(conn->protect_mutex);
        conn->requests.push_back(
            ExtensionConnection::ProtectRequest{static_cast<int>(id), received_fd});
        conn->request_fds[static_cast<int>(id)] = received_fd;
        conn->protect_condition.notify_all();
      }
      continue;
    }
    if (received_fd >= 0) {
      close(received_fd);
    }
  }
  {
    std::lock_guard<std::mutex> lock(conn->protect_mutex);
    conn->alive.store(false);
    conn->protect_condition.notify_all();
  }
  Log("vpn extension connection closed");
}

// ------------------------------------------------------------ NAPI helpers

std::string GetStringArg(napi_env env, napi_value value) {
  size_t length = 0;
  if (napi_get_value_string_utf8(env, value, nullptr, 0, &length) != napi_ok) {
    return {};
  }
  std::vector<char> buffer(length + 1);
  size_t written = 0;
  napi_get_value_string_utf8(env, value, buffer.data(), buffer.size(), &written);
  return std::string(buffer.data(), written);
}

double GetNumberArg(napi_env env, napi_value value, double fallback = 0) {
  double number = fallback;
  if (napi_get_value_double(env, value, &number) != napi_ok) {
    return fallback;
  }
  return number;
}

bool GetBoolArg(napi_env env, napi_value value, bool fallback = false) {
  bool result = fallback;
  if (napi_get_value_bool(env, value, &result) != napi_ok) {
    return fallback;
  }
  return result;
}

napi_value MakeString(napi_env env, const std::string &value) {
  napi_value result = nullptr;
  napi_create_string_utf8(env, value.c_str(), value.size(), &result);
  return result;
}

napi_value MakeBool(napi_env env, bool value) {
  napi_value result = nullptr;
  napi_get_boolean(env, value, &result);
  return result;
}

napi_value MakeNumber(napi_env env, double value) {
  napi_value result = nullptr;
  napi_create_double(env, value, &result);
  return result;
}

napi_value MakeUndefined(napi_env env) {
  napi_value result = nullptr;
  napi_get_undefined(env, &result);
  return result;
}

struct AsyncWork {
  napi_env env = nullptr;
  napi_async_work work = nullptr;
  napi_deferred deferred = nullptr;
  std::function<std::string()> run;
  std::string result;
};

void ExecuteAsync(napi_env, void *data) {
  auto *work = static_cast<AsyncWork *>(data);
  work->result = work->run();
}

void CompleteAsync(napi_env env, napi_status, void *data) {
  auto *work = static_cast<AsyncWork *>(data);
  napi_value value = MakeString(env, work->result);
  napi_resolve_deferred(env, work->deferred, value);
  napi_delete_async_work(env, work->work);
  delete work;
}

napi_value StartAsyncString(napi_env env, const std::string &name,
                            std::function<std::string()> run) {
  auto *work = new AsyncWork();
  work->env = env;
  work->run = std::move(run);
  napi_value promise = nullptr;
  napi_create_promise(env, &work->deferred, &promise);
  napi_value resource_name = MakeString(env, name);
  napi_create_async_work(env, nullptr, resource_name, ExecuteAsync, CompleteAsync,
                         work, &work->work);
  napi_queue_async_work(env, work->work);
  return promise;
}

// ----------------------------------------------------------- NAPI methods

napi_value StartCore(napi_env env, napi_callback_info) {
  ClearError();
  return MakeNumber(env, EnsureCoreLoaded() ? 0 : -1);
}

napi_value LastError(napi_env env, napi_callback_info) {
  return MakeString(env, GetError());
}

napi_value OpenServiceSession(napi_env env, napi_callback_info) {
  ClearError();
  if (!EnsureCoreLoaded()) {
    return MakeNumber(env, 0);
  }
  std::lock_guard<std::mutex> lock(g_service_mutex);
  if (g_service_session != nullptr) {
    return MakeNumber(env, static_cast<double>(g_service_session->handle));
  }
  auto session = std::make_shared<ServiceSession>();
  auto *context = new SessionContext{session};
  const uint64_t handle = g_core.open_callback(DeliverSessionFrame, context,
                                               ReleaseSessionContext);
  if (handle == 0) {
    SetError("core refused the service session");
    return MakeNumber(env, 0);
  }
  session->handle = handle;
  g_service_session = session;
  return MakeNumber(env, static_cast<double>(handle));
}

napi_value CloseServiceSession(napi_env env, napi_callback_info info) {
  napi_value args[1] = {nullptr};
  size_t argc = 1;
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  const uint64_t handle =
      static_cast<uint64_t>(GetNumberArg(env, args[0], 0));
  std::shared_ptr<ServiceSession> session;
  {
    std::lock_guard<std::mutex> lock(g_service_mutex);
    if (g_service_session != nullptr && g_service_session->handle == handle) {
      session = g_service_session;
      g_service_session.reset();
    }
  }
  if (session != nullptr) {
    {
      std::lock_guard<std::mutex> lock(session->mutex);
      session->alive = false;
      session->condition.notify_all();
    }
    g_core.close(handle);
  }
  return MakeUndefined(env);
}

napi_value SendServiceFrame(napi_env env, napi_callback_info info) {
  napi_value args[2] = {nullptr, nullptr};
  size_t argc = 2;
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  const uint64_t handle =
      static_cast<uint64_t>(GetNumberArg(env, args[0], 0));
  const std::string frame = GetStringArg(env, args[1]);
  auto session = CurrentServiceSession(handle);
  if (session == nullptr || frame.empty()) {
    return MakeBool(env, false);
  }
  {
    std::lock_guard<std::mutex> lock(session->mutex);
    if (!session->alive) {
      return MakeBool(env, false);
    }
  }
  const int sent = g_core.send(
      handle, reinterpret_cast<const uint8_t *>(frame.data()), frame.size());
  return MakeBool(env, sent != 0);
}

napi_value TakeServiceFrame(napi_env env, napi_callback_info info) {
  napi_value args[2] = {nullptr, nullptr};
  size_t argc = 2;
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  const uint64_t handle =
      static_cast<uint64_t>(GetNumberArg(env, args[0], 0));
  const int timeout = static_cast<int>(GetNumberArg(env, args[1], 2000));
  auto session = CurrentServiceSession(handle);
  if (session == nullptr) {
    return StartAsyncString(env, "takeServiceFrame",
                            []() { return std::string(); });
  }
  return StartAsyncString(env, "takeServiceFrame", [session, timeout]() {
    std::unique_lock<std::mutex> lock(session->mutex);
    session->condition.wait_for(
        lock, std::chrono::milliseconds(timeout),
        [&]() { return !session->frames.empty() || !session->alive; });
    if (session->frames.empty()) {
      return std::string();
    }
    std::string frame = std::move(session->frames.front());
    session->frames.pop_front();
    return frame;
  });
}

napi_value AdoptFd(napi_env env, napi_callback_info info) {
  napi_value args[1] = {nullptr};
  size_t argc = 1;
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  const int fd = static_cast<int>(GetNumberArg(env, args[0], -1));
  if (!EnsureCoreLoaded()) {
    return MakeNumber(env, 0);
  }
  const uint64_t handle = g_core.adopt_fd(fd);
  return MakeNumber(env, static_cast<double>(handle));
}

napi_value CloseFd(napi_env env, napi_callback_info info) {
  napi_value args[1] = {nullptr};
  size_t argc = 1;
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  const int fd = static_cast<int>(GetNumberArg(env, args[0], -1));
  if (fd >= 0) {
    close(fd);
  }
  return MakeUndefined(env);
}

napi_value SetPlatformHost(napi_env env, napi_callback_info info) {
  napi_value args[1] = {nullptr};
  size_t argc = 1;
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  const bool enabled = GetBoolArg(env, args[0], false);
  ClearError();
  if (!EnsureCoreLoaded()) {
    return MakeBool(env, false);
  }
  const int result =
      g_core.set_host(enabled ? &g_platform_host : nullptr);
  if (result != 0) {
    SetError("concord_set_platform_host failed: " + std::to_string(result));
  }
  return MakeBool(env, result == 0);
}

napi_value StartVpnHost(napi_env env, napi_callback_info info) {
  napi_value args[1] = {nullptr};
  size_t argc = 1;
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  const std::string path = GetStringArg(env, args[0]);
  ClearError();
  std::lock_guard<std::mutex> lock(g_host.listen_mutex);
  return MakeBool(env, StartHostLocked(path));
}

napi_value WaitVpnEvent(napi_env env, napi_callback_info info) {
  napi_value args[1] = {nullptr};
  size_t argc = 1;
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  const int timeout = static_cast<int>(GetNumberArg(env, args[0], 2000));
  return StartAsyncString(env, "waitVpnEvent", [timeout]() {
    std::unique_lock<std::mutex> lock(g_host.event_mutex);
    g_host.event_condition.wait_for(lock, std::chrono::milliseconds(timeout),
                                    [&]() { return !g_host.events.empty(); });
    if (g_host.events.empty()) {
      return std::string();
    }
    HostEvent event = std::move(g_host.events.front());
    g_host.events.pop_front();
    return event.json;
  });
}

napi_value ConnectVpnHost(napi_env env, napi_callback_info info) {
  napi_value args[1] = {nullptr};
  size_t argc = 1;
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  const std::string path = GetStringArg(env, args[0]);
  ClearError();
  if (path.empty() || path.size() >= sizeof(sockaddr_un::sun_path)) {
    SetError("invalid vpn socket path");
    return MakeNumber(env, 0);
  }
  const int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0) {
    SetError("extension socket failed: " + std::string(strerror(errno)));
    return MakeNumber(env, 0);
  }
  struct sockaddr_un address{};
  address.sun_family = AF_UNIX;
  std::strncpy(address.sun_path, path.c_str(), sizeof(address.sun_path) - 1);
  if (connect(fd, reinterpret_cast<struct sockaddr *>(&address),
              sizeof(address)) != 0) {
    SetError("extension connect failed: " + std::string(strerror(errno)));
    close(fd);
    return MakeNumber(env, 0);
  }
  auto conn = std::make_shared<ExtensionConnection>();
  conn->fd = fd;
  int id = 0;
  {
    std::lock_guard<std::mutex> lock(g_extension_mutex);
    id = g_next_extension_id++;
    g_extension_connections[id] = conn;
  }
  conn->reader_thread = std::thread(ReadExtensionConnection, conn);
  conn->reader_thread.detach();
  return MakeNumber(env, id);
}

std::shared_ptr<ExtensionConnection> ExtensionConnectionById(int id) {
  std::lock_guard<std::mutex> lock(g_extension_mutex);
  const auto found = g_extension_connections.find(id);
  return found == g_extension_connections.end() ? nullptr : found->second;
}

napi_value SendTunFd(napi_env env, napi_callback_info info) {
  napi_value args[2] = {nullptr, nullptr};
  size_t argc = 2;
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  const int id = static_cast<int>(GetNumberArg(env, args[0], 0));
  const int fd = static_cast<int>(GetNumberArg(env, args[1], -1));
  auto conn = ExtensionConnectionById(id);
  if (conn == nullptr || fd < 0) {
    return MakeBool(env, false);
  }
  std::lock_guard<std::mutex> lock(conn->send_mutex);
  return MakeBool(env, SendMessage(conn->fd, "{\"type\":\"tun\"}", fd));
}

napi_value SendVpnStatus(napi_env env, napi_callback_info info) {
  napi_value args[3] = {nullptr, nullptr, nullptr};
  size_t argc = 3;
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  const int id = static_cast<int>(GetNumberArg(env, args[0], 0));
  const std::string state = GetStringArg(env, args[1]);
  const std::string message = GetStringArg(env, args[2]);
  auto conn = ExtensionConnectionById(id);
  if (conn == nullptr) {
    return MakeBool(env, false);
  }
  const std::string payload = "{\"type\":\"status\",\"state\":\"" +
                              JsonEscape(state) + "\",\"message\":\"" +
                              JsonEscape(message) + "\"}";
  std::lock_guard<std::mutex> lock(conn->send_mutex);
  return MakeBool(env, SendMessage(conn->fd, payload, -1));
}

napi_value WaitProtectRequest(napi_env env, napi_callback_info info) {
  napi_value args[2] = {nullptr, nullptr};
  size_t argc = 2;
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  const int id = static_cast<int>(GetNumberArg(env, args[0], 0));
  const int timeout = static_cast<int>(GetNumberArg(env, args[1], 2000));
  auto conn = ExtensionConnectionById(id);
  if (conn == nullptr) {
    return StartAsyncString(env, "waitProtectRequest",
                            []() { return std::string("{\"closed\":true}"); });
  }
  return StartAsyncString(env, "waitProtectRequest", [conn, timeout]() {
    std::unique_lock<std::mutex> lock(conn->protect_mutex);
    conn->protect_condition.wait_for(
        lock, std::chrono::milliseconds(timeout),
        [&]() { return !conn->requests.empty() || !conn->alive.load(); });
    if (conn->requests.empty()) {
      return conn->alive.load() ? std::string()
                                : std::string("{\"closed\":true}");
    }
    const auto request = conn->requests.front();
    conn->requests.pop_front();
    return "{\"id\":" + std::to_string(request.id) + ",\"fd\":" +
           std::to_string(request.fd) + "}";
  });
}

napi_value ReplyProtect(napi_env env, napi_callback_info info) {
  napi_value args[3] = {nullptr, nullptr, nullptr};
  size_t argc = 3;
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  const int id = static_cast<int>(GetNumberArg(env, args[0], 0));
  const int request_id = static_cast<int>(GetNumberArg(env, args[1], 0));
  const bool ok = GetBoolArg(env, args[2], false);
  auto conn = ExtensionConnectionById(id);
  if (conn == nullptr) {
    return MakeBool(env, false);
  }
  {
    std::lock_guard<std::mutex> lock(conn->protect_mutex);
    conn->request_fds.erase(request_id);
  }
  const std::string payload = "{\"type\":\"protectResult\",\"id\":" +
                              std::to_string(request_id) +
                              ",\"ok\":" + (ok ? "true" : "false") + "}";
  bool sent;
  {
    std::lock_guard<std::mutex> lock(conn->send_mutex);
    sent = SendMessage(conn->fd, payload, -1);
  }
  return MakeBool(env, sent);
}

napi_value CloseVpnConnection(napi_env env, napi_callback_info info) {
  napi_value args[1] = {nullptr};
  size_t argc = 1;
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  const int id = static_cast<int>(GetNumberArg(env, args[0], 0));
  std::shared_ptr<ExtensionConnection> conn;
  {
    std::lock_guard<std::mutex> lock(g_extension_mutex);
    const auto found = g_extension_connections.find(id);
    if (found != g_extension_connections.end()) {
      conn = found->second;
      g_extension_connections.erase(found);
    }
  }
  if (conn != nullptr) {
    {
      std::lock_guard<std::mutex> lock(conn->protect_mutex);
      conn->alive.store(false);
      conn->request_fds.clear();
      conn->protect_condition.notify_all();
    }
    shutdown(conn->fd, SHUT_RDWR);
    close(conn->fd);
  }
  return MakeUndefined(env);
}

napi_value Init(napi_env env, napi_value exports) {
  napi_property_descriptor desc[] = {
      {"startCore", nullptr, StartCore, nullptr, nullptr, nullptr,
       napi_default, nullptr},
      {"lastError", nullptr, LastError, nullptr, nullptr, nullptr,
       napi_default, nullptr},
      {"openServiceSession", nullptr, OpenServiceSession, nullptr, nullptr,
       nullptr, napi_default, nullptr},
      {"closeServiceSession", nullptr, CloseServiceSession, nullptr, nullptr,
       nullptr, napi_default, nullptr},
      {"sendServiceFrame", nullptr, SendServiceFrame, nullptr, nullptr,
       nullptr, napi_default, nullptr},
      {"takeServiceFrame", nullptr, TakeServiceFrame, nullptr, nullptr,
       nullptr, napi_default, nullptr},
      {"adoptFd", nullptr, AdoptFd, nullptr, nullptr, nullptr, napi_default,
       nullptr},
      {"closeFd", nullptr, CloseFd, nullptr, nullptr, nullptr, napi_default,
       nullptr},
      {"setPlatformHost", nullptr, SetPlatformHost, nullptr, nullptr, nullptr,
       napi_default, nullptr},
      {"startVpnHost", nullptr, StartVpnHost, nullptr, nullptr, nullptr,
       napi_default, nullptr},
      {"waitVpnEvent", nullptr, WaitVpnEvent, nullptr, nullptr, nullptr,
       napi_default, nullptr},
      {"connectVpnHost", nullptr, ConnectVpnHost, nullptr, nullptr, nullptr,
       napi_default, nullptr},
      {"sendTunFd", nullptr, SendTunFd, nullptr, nullptr, nullptr,
       napi_default, nullptr},
      {"sendVpnStatus", nullptr, SendVpnStatus, nullptr, nullptr, nullptr,
       napi_default, nullptr},
      {"waitProtectRequest", nullptr, WaitProtectRequest, nullptr, nullptr,
       nullptr, napi_default, nullptr},
      {"replyProtect", nullptr, ReplyProtect, nullptr, nullptr, nullptr,
       napi_default, nullptr},
      {"closeVpnConnection", nullptr, CloseVpnConnection, nullptr, nullptr,
       nullptr, napi_default, nullptr},
  };
  napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
  return exports;
}

}  // namespace

static napi_module entryModule = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "entry",
    .nm_priv = nullptr,
    .reserved = {0},
};

extern "C" __attribute__((constructor)) void RegisterEntryModule(void) {
  napi_module_register(&entryModule);
}
